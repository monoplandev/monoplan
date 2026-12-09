// The Agenda widget: today's open rows, then what is next, on the home
// screen. It runs no engine: it draws the snapshot the app leaves in
// the app group's container (`AgendaSnapshot` in MonoplanMacKit, which
// says what that costs), so it is as fresh as the app's last read of
// the agenda. The app reloads it whenever that read changes; by itself
// it only redraws at midnight, when "today" moves. Display only: a tap
// anywhere opens the app.

import MonoplanMacKit
import SwiftUI
import WidgetKit

@main
struct MonoplanWidgets: WidgetBundle {
    var body: some Widget {
        AgendaWidget()
    }
}

struct AgendaWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: AgendaSnapshot.widgetKind, provider: AgendaProvider()) { entry in
            AgendaWidgetView(entry: entry)
                .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("Agenda")
        .description("Today, and what is next.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct AgendaEntry: TimelineEntry {
    let date: Date
    /// Nil when there is no snapshot: signed out, or the app has not
    /// read the agenda yet.
    let days: [AgendaDay]?
}

struct AgendaProvider: TimelineProvider {
    private func days() -> [AgendaDay]? {
        AgendaSnapshot.url().flatMap(AgendaSnapshot.read(from:))
    }

    func placeholder(in context: Context) -> AgendaEntry {
        AgendaEntry(date: Date(), days: [])
    }

    func getSnapshot(in context: Context, completion: @escaping (AgendaEntry) -> Void) {
        completion(AgendaEntry(date: Date(), days: days()))
    }

    /// Now, and again at the next midnight, when the same snapshot
    /// reads differently (`WidgetAgenda.lines` takes the date).
    func getTimeline(in context: Context, completion: @escaping (Timeline<AgendaEntry>) -> Void) {
        let now = Date()
        let days = days()
        var entries = [AgendaEntry(date: now, days: days)]
        let calendar = Calendar.current
        if let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) {
            entries.append(AgendaEntry(date: midnight, days: days))
        }
        completion(Timeline(entries: entries, policy: .atEnd))
    }
}

struct AgendaWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: AgendaEntry

    /// How many lines fit under the title.
    private var limit: Int {
        switch family {
        case .systemLarge: return 11
        case .systemMedium: return 4
        default: return 4
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                // The day's name, short where the full one has no room
                // beside the date (the small widget on a long weekday).
                ViewThatFits(in: .horizontal) {
                    Text(Self.weekday(entry.date, .wide))
                    Text(Self.weekday(entry.date, .abbreviated))
                }
                .font(.headline)
                .lineLimit(1)
                Spacer(minLength: 4)
                Text(entry.date, format: .dateTime.day().month(.abbreviated))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            if let days = entry.days {
                content(WidgetAgenda.lines(from: days, on: entry.date, limit: limit))
            } else {
                note(String(localized: "Open Monoplan to load your agenda."))
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func content(_ agenda: (lines: [WidgetLine], todayCount: Int)) -> some View {
        if agenda.todayCount == 0 {
            note(agenda.lines.isEmpty ? String(localized: "Nothing scheduled.") : String(localized: "Nothing today."))
        }
        ForEach(agenda.lines) { line in
            switch line {
            case .heading(let day):
                Text(Self.heading(day))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
            case .row(let row):
                AgendaWidgetRow(row: row, compact: family == .systemSmall)
            }
        }
        // Today's rows the widget had no room for.
        let shown = agenda.lines.prefix { if case .row = $0 { return true } else { return false } }.count
        if agenda.todayCount > shown {
            Text("+\(agenda.todayCount - shown) more")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    /// The day's name as a title ("Wednesday"; capitalised, since some
    /// languages write weekdays in lower case).
    static func weekday(_ date: Date, _ width: Date.FormatStyle.Symbol.Weekday) -> String {
        date.formatted(.dateTime.weekday(width)).localizedCapitalized
    }

    /// "Tomorrow", or the day spelled out ("Fri 7 Nov").
    static func heading(_ day: String, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let date = Agenda.start(of: day, calendar: calendar) else { return day }
        if calendar.isDateInTomorrow(date) { return String(localized: "Tomorrow") }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }
}

/// One row: a small empty checkbox like the app's (`ItemCheckbox`; its
/// border red when overdue), or for an event
/// the Calendar's event pill (the grey upright bar, as tall as the row),
/// the text, and the time when timed (under the text where the widget
/// is narrow, beside it otherwise).
struct AgendaWidgetRow: View {
    let row: WidgetRow
    let compact: Bool

    /// The checkbox's side, sized with the row's text (Dynamic Type).
    @ScaledMetric(relativeTo: .subheadline) private var box: CGFloat = 11

    private var overdue: Bool { row.tone == "overdue" }

    /// The item's text; one with none (the web makes them) says so,
    /// in secondary ink.
    private var title: Text {
        row.text.isEmpty ? Text("Untitled").foregroundStyle(.secondary) : Text(verbatim: row.text)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if row.event {
                // The checkbox's place; the pill is drawn over the row.
                Color.clear.frame(width: box, height: 1)
            } else {
                // The app's checkbox, small: the same corner and border
                // in proportion. Not a control; a tap opens the app.
                RoundedRectangle(cornerRadius: box * 0.32, style: .continuous)
                    .strokeBorder(overdue ? AnyShapeStyle(.red) : AnyShapeStyle(.tertiary), lineWidth: 1.25)
                    .frame(width: box, height: box)
                    // Its middle level with the middle of the capitals.
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 0.5 }
            }
            if compact, let time = row.time {
                Text("\(Text(time).foregroundStyle(.secondary).monospacedDigit()) \(title)")
                    .font(.subheadline)
                    .lineLimit(1)
            } else {
                title
                    .font(.subheadline)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let time = row.time {
                    Text(time)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .overlay(alignment: .leading) {
            if row.event {
                Capsule()
                    .fill(.tertiary)
                    .frame(width: 3)
                    .padding(.vertical, 1)
                    .frame(width: box)
            }
        }
        // Item text is the user's: redacted where the system hides
        // sensitive widget content (a locked phone).
        .privacySensitive()
    }
}
