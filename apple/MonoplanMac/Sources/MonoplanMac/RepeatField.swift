// The item panel's repeat row (spec/events-plan.md "Repeating events"):
// the web's `RepeatField.tsx`, and the rules' words
// (`js/web/src/repeatLabel.ts`). The last row of its menu, "Custom…",
// opens the editor for every other rule on the row (`RepeatCustom.swift`).

import MonoplanCore
import MonoplanMacKit
import SwiftUI

extension RepeatRule {
    /// The rule taken apart; nil for one this build does not know.
    var parts: RepeatParts? {
        switch self {
        case .daily: return RepeatParts(unit: .day)
        case .weekdays: return RepeatParts(unit: .week, days: [0, 1, 2, 3, 4])
        case .weekly: return RepeatParts(unit: .week)
        case .monthly: return RepeatParts(unit: .month)
        case .custom(let rule): return RepeatParts(rule: rule)
        }
    }

    /// Moving one of its occurrences to another day leaves it be.
    var namesWeekdays: Bool { parts?.namesWeekdays ?? false }
}

/// How an event repeats, under the Event / Reminder menu: a click offers the basic
/// rules, then "Custom…", checked while the event's rule is none of them.
/// The weekly and monthly ones name the day they fall on, read off the
/// event's own date. A muted "Repeat" while it does not, as the other
/// rows with nothing set.
struct RepeatField: View {
    let rule: RepeatRule?
    /// The event's `when` on this device's clock.
    let when: String
    let set: (RepeatRule?) -> Void

    @State private var customOpen = false

    private static let basic: [RepeatRule] = [.daily, .weekdays, .weekly, .monthly]
    private var isCustom: Bool { rule.map { !Self.basic.contains($0) } ?? false }

    static func label(_ rule: RepeatRule?, when: String, locale: Locale = .current) -> String {
        guard let rule else { return String(localized: "Does not repeat") }
        if rule == .weekdays { return String(localized: "Every weekday") }
        guard let parts = rule.parts, let day = CalDay(stamp: when) else {
            return String(localized: "Custom repeat")
        }
        return RepeatWords.rule(parts, day: day, locale: locale)
    }

    var body: some View {
        let label = Self.label(rule, when: when)
        Menu {
            // Toggles, the menu's checked rows: a click on the checked
            // one is told too, so "Custom…" opens its rule again.
            row(nil)
            Divider()
            ForEach(Self.basic, id: \.self) { row($0) }
            Divider()
            Toggle(
                "Custom…",
                isOn: Binding(
                    get: { isCustom },
                    // Once the menu has gone: it would take the popover
                    // with it.
                    set: { _ in DispatchQueue.main.async { customOpen = true } }))
        } label: {
            PanelField(
                text: rule == nil ? String(localized: "Repeat") : label,
                empty: rule == nil, selectable: false
            ) {
                Image(systemName: "repeat")
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        // A custom rule's words can be longer than the row.
        .help(isCustom ? label : "")
        .accessibilityLabel("Repeat")
        .accessibilityValue(Text(verbatim: label))
        .popover(isPresented: $customOpen, arrowEdge: .bottom) {
            if let day = CalDay(stamp: when) {
                RepeatCustom(parts: rule?.parts, day: day) { parts in
                    customOpen = false
                    if parts != rule?.parts { set(.custom(rule: parts.rule)) }
                } cancel: {
                    customOpen = false
                }
            }
        }
        .background(PopoverShield(active: customOpen) { customOpen = false })
    }

    private func row(_ offer: RepeatRule?) -> some View {
        Toggle(
            isOn: Binding(
                get: { offer == rule },
                set: { _ in if offer != rule { set(offer) } })
        ) {
            Text(verbatim: Self.label(offer, when: when))
        }
    }
}

/// The rules in words. What a rule leaves out (its weekday or its date)
/// is named off `day`, the event's own.
enum RepeatWords {
    /// "Every 2 weeks on Mon and Wed, until 30 Jun 2027".
    static func rule(_ parts: RepeatParts, day: CalDay, locale: Locale = .current) -> String {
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
    static func monthDay(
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

    static func unit(_ unit: RepeatParts.Unit, _ n: Int) -> String {
        switch unit {
        case .day: return n == 1 ? String(localized: "day") : String(localized: "days")
        case .week: return n == 1 ? String(localized: "week") : String(localized: "weeks")
        case .month: return n == 1 ? String(localized: "month") : String(localized: "months")
        case .year: return n == 1 ? String(localized: "year") : String(localized: "years")
        }
    }

    enum Style { case long, short, narrow }

    /// A weekday's name, from Monday (0).
    static func weekday(_ weekday: Int, _ style: Style, locale: Locale = .current) -> String {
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
    static func date(_ day: CalDay, locale: Locale = .current) -> String {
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
        Agenda.start(of: day.stamp, calendar: DateOffers.calendar) ?? Date()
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
