// The mini calendar at the top of the sidebar (`spec/calendar-plan.md`
// "Mini calendar"; the web's `MiniCalendar.tsx`): a month at a glance,
// pinned over the rows. Off by default (Settings › Appearance › Sidebar
// "Mini calendar", `navMiniCalShownKey`).
//
// A click on a day opens the Calendar with that day's header at the top
// (`MainWindowModel.showDay`). The panel's item has its day ringed, the
// days with an event are underlined, and while the Calendar is shown
// the days on screen are one band, the month following its first day.
// The month itself is `MiniCalView`, the date fields' one.
//
// It sits in a scroll view that never scrolls. The window's bar is clear
// over a pane whose scroll view reaches the top and is at rest; with the
// calendar there as a plain view the bar had none to go by, and showed
// its ground and line all the time.

import MonoplanMacKit
import SwiftUI

/// A view of its own, so that the band moving with a scroll draws this
/// again and not the whole sidebar.
struct SidebarMiniCal: View {
    let model: MainWindowModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                SidebarMonth(
                    marked: model.capture == nil ? model.detail?.item.when.flatMap(CalDay.init(stamp:)) : nil,
                    shown: model.agendaDays,
                    eventDays: model.eventDays,
                    pick: { model.showDay($0) })
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
            .scrollDisabled(true)
            .scrollIndicators(.never)
            // As tall as the month, no more.
            .fixedSize(horizontal: false, vertical: true)
            Rectangle().fill(Color.border).frame(height: 0.5)
        }
        // The event days are read only while this is up.
        .onAppear { model.reload() }
    }
}

private struct SidebarMonth: NSViewRepresentable {
    let marked: CalDay?
    /// The Calendar's days on screen, both ends in.
    let shown: ClosedRange<String>?
    let eventDays: Set<CalDay>
    let pick: (CalDay) -> Void

    func makeNSView(context: Context) -> MiniCalView {
        let view = MiniCalView(calendar: DateOffers.calendar)
        view.leading = true
        view.setContentHuggingPriority(.required, for: .vertical)
        view.setContentCompressionResistancePriority(.required, for: .vertical)
        // As narrow as the sidebar is dragged, and as wide.
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        apply(to: view)
        return view
    }

    func updateNSView(_ view: MiniCalView, context: Context) { apply(to: view) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MiniCalView, context: Context) -> CGSize? {
        let own = nsView.intrinsicContentSize
        return CGSize(width: proposal.width ?? own.width, height: own.height)
    }

    private func apply(to view: MiniCalView) {
        view.onPick = pick
        view.update {
            $0.setEventDays(eventDays)
            $0.setMarkedDay(marked)
            if let shown, let from = CalDay(stamp: shown.lowerBound), let to = CalDay(stamp: shown.upperBound) {
                $0.setRange(start: from, end: to.shifted(days: 1))
            } else {
                $0.clearRange()
            }
        }
    }
}
