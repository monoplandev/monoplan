// The repeat rules' words (`js/web/src/repeatLabel.ts`), for the Mac app
// and the iOS one. The strings are looked up in the app's own catalog, so
// each app's has them, and `check-strings.ts` counts this file as both
// apps'.

import Foundation

/// The rules in words. What a rule leaves out (its weekday or its date)
/// is named off `day`, the event's own.
public enum RepeatWords {
    /// "Every 2 weeks on Mon and Wed, until 30 Jun 2027".
    public static func rule(_ parts: RepeatParts, day: CalDay, locale: Locale = .current) -> String {
        var out = every(parts.unit, parts.interval)
        switch parts.unit {
        case .day: break
        case .week:
            let days = (parts.days ?? [RepeatParts.weekday(of: day)]).sorted()
            let names = days.map { weekday($0, days.count > 1 ? .short : .long, locale: locale) }
                .formatted(.list(type: .and).locale(locale))
            out = String(localized: "\(out) on \(names)")
        case .month, .year:
            out = monthDay(parts, after: out, day: day, locale: locale)
        }
        switch parts.end {
        case .never: return out
        case .until(let last): return String(localized: "\(out), until \(date(last, locale: locale))")
        case .count(1): return String(localized: "\(out), 1 time in total")
        case .count(let count): return String(localized: "\(out), \(count) times in total")
        }
    }

    private static func every(_ unit: RepeatParts.Unit, _ n: Int) -> String {
        switch unit {
        case .day: return n == 1 ? String(localized: "Every day") : String(localized: "Every \(n) days")
        case .week: return n == 1 ? String(localized: "Every week") : String(localized: "Every \(n) weeks")
        case .month: return n == 1 ? String(localized: "Every month") : String(localized: "Every \(n) months")
        case .year: return n == 1 ? String(localized: "Every year") : String(localized: "Every \(n) years")
        }
    }

    /// The day a monthly or yearly rule falls on: after `every` ("Every
    /// month on the 9th"), or alone ("On the 9th").
    public static func monthDay(
        _ parts: RepeatParts, after every: String? = nil, day: CalDay, locale: Locale = .current
    ) -> String {
        guard let on = parts.on else {
            if parts.unit == .month {
                let date = ordinal(day.day, locale: locale)
                return every.map { String(localized: "\($0) on the \(date)") } ?? String(localized: "On the \(date)")
            }
            let date = start(day).formatted(Date.FormatStyle(locale: locale).day().month(.wide))
            return every.map { String(localized: "\($0) on \(date)") } ?? String(localized: "On \(date)")
        }
        let nth = nth(on.nth)
        let weekday = weekday(on.weekday, .long, locale: locale)
        if parts.unit == .month {
            return every.map { String(localized: "\($0) on the \(nth) \(weekday)") }
                ?? String(localized: "On the \(nth) \(weekday)")
        }
        let month = calendar(locale).standaloneMonthSymbols[(parts.month ?? day.month) - 1]
        return every.map { String(localized: "\($0) on the \(nth) \(weekday) of \(month)") }
            ?? String(localized: "On the \(nth) \(weekday) of \(month)")
    }

    public static func unit(_ unit: RepeatParts.Unit, _ n: Int) -> String {
        switch unit {
        case .day: return n == 1 ? String(localized: "day") : String(localized: "days")
        case .week: return n == 1 ? String(localized: "week") : String(localized: "weeks")
        case .month: return n == 1 ? String(localized: "month") : String(localized: "months")
        case .year: return n == 1 ? String(localized: "year") : String(localized: "years")
        }
    }

    public enum Style: Sendable { case long, short, narrow }

    /// A weekday's name, from Monday (0).
    public static func weekday(_ weekday: Int, _ style: Style, locale: Locale = .current) -> String {
        let calendar = calendar(locale)
        let names: [String]
        switch style {
        case .long: names = calendar.standaloneWeekdaySymbols
        case .short: names = calendar.shortStandaloneWeekdaySymbols
        case .narrow: names = calendar.veryShortStandaloneWeekdaySymbols
        }
        return names[(weekday + 1) % 7]
    }

    /// "30 Jun 2027".
    public static func date(_ day: CalDay, locale: Locale = .current) -> String {
        start(day).formatted(Date.FormatStyle(locale: locale).day().month(.abbreviated).year())
    }

    private static func nth(_ nth: Int) -> String {
        switch nth {
        case 1: return String(localized: "first")
        case 2: return String(localized: "second")
        case 3: return String(localized: "third")
        case 4: return String(localized: "fourth")
        default: return String(localized: "last")
        }
    }

    private static func start(_ day: CalDay) -> Date {
        Agenda.start(of: day.stamp, calendar: calendar(.current)) ?? Date()
    }

    private static func calendar(_ locale: Locale) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        return calendar
    }

    /// "1st", "22nd": English only, the other languages say the number.
    private static func ordinal(_ number: Int, locale: Locale) -> String {
        guard locale.language.languageCode == .english else { return "\(number)" }
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .ordinal
        return formatter.string(from: NSNumber(value: number)) ?? "\(number)"
    }
}
