import Foundation

/// The short date a list row or a board card shows after its title, the
/// web's `formatWhenBadge` (`js/web/src/format.tsx`): today and tomorrow
/// by name, the next days of the week by their short weekday, any other
/// day (past days too) as a short date, with the year when it is not
/// this one; a timed value adds its wall-clock time ("Today 14:30",
/// "Fri 3 PM"). A past date is never judged: nothing is owed, and the
/// useful fact is which day.
public enum WhenBadge {
    public struct Label: Equatable {
        public let text: String
        /// The day is today: shown in the warning colour.
        public let today: Bool
    }

    /// The label for `when` (`YYYY-MM-DD` or `YYYY-MM-DDTHH:MM`) seen
    /// on the day `now` falls on, nil for a value that is not a day.
    /// `labels` names today and tomorrow, in the app's language.
    public static func label(
        _ when: String, now: Date, labels: (today: String, tomorrow: String),
        calendar: Calendar = .current, locale: Locale = .current
    ) -> Label? {
        guard let day = Agenda.start(of: String(when.prefix(10)), calendar: calendar) else { return nil }
        let today = calendar.startOfDay(for: now)
        guard let days = calendar.dateComponents([.day], from: today, to: day).day else { return nil }
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let text: String
        switch days {
        case 0: text = labels.today
        case 1: text = labels.tomorrow
        case 2..<7: text = day.formatted(style.weekday(.abbreviated))
        default:
            style = style.day().month(.abbreviated)
            if !calendar.isDate(day, equalTo: today, toGranularity: .year) { style = style.year() }
            text = day.formatted(style)
        }
        guard let time = time(when, on: day, calendar: calendar, locale: locale) else {
            return Label(text: text, today: days == 0)
        }
        return Label(text: text + " " + time, today: days == 0)
    }

    /// A timed value's wall-clock time, in the locale's hour cycle; a
    /// 12-hour clock drops ":00" from a time on the hour ("3 PM"), as the
    /// web's `formatClockTime` does. Nil when all-day.
    static func time(_ when: String, on day: Date, calendar: Calendar, locale: Locale) -> String? {
        guard when.count == 16, let minutes = WhenSpan.clock(of: when),
            let at = calendar.date(byAdding: .minute, value: minutes, to: day)
        else { return nil }
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        if minutes % 60 == 0, twelveHour(locale) {
            return at.formatted(style.hour(.defaultDigits(amPM: .abbreviated)))
        }
        return at.formatted(style.hour().minute())
    }

    /// The locale's clock is 12-hour (its hour pattern carries an a.m. /
    /// p.m. marker).
    static func twelveHour(_ locale: Locale) -> Bool {
        (DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: locale) ?? "").contains("a")
    }
}
