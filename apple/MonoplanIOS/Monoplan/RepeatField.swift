// What a date means and how it repeats, the last rows of the date page's
// form (`ItemDateEditor`; spec/events-plan.md): the Event / Reminder menu
// (`DateKindField`), and under it on an event the repeat row
// (`RepeatField`), the web's and the Mac's. The repeat menu's last row,
// "Custom…", opens the editor for every other rule as a sheet
// (`RepeatCustom.swift`).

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

/// A row of the form that opens a menu: its glyph, as the date's boxes
/// have, what it says, and the system's mark of a menu at the end.
private struct MenuRow<Glyph: View>: View {
    let text: String
    /// Nothing set: muted.
    var empty = false
    @ViewBuilder let glyph: Glyph

    var body: some View {
        HStack(spacing: 8) {
            glyph.foregroundStyle(.secondary).frame(width: 20)
            Text(verbatim: text)
                .foregroundStyle(empty ? .tertiary : .primary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.up.chevron.down")
                .font(.footnote)
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

/// What a dated item's date means: something that happens then, or
/// something to do by then ("Reminder" is the event flag off: a task, and
/// no notification by itself). `locked` is a span past one day: such an
/// item is an event whatever its flag says, so Reminder cannot be picked
/// until the span is one day again, and the menu says why.
struct DateKindField: View {
    let event: Bool
    let locked: Bool
    let set: (Bool) -> Void

    private var isEvent: Bool { event || locked }

    var body: some View {
        let name = isEvent ? String(localized: "Event") : String(localized: "Reminder")
        Menu {
            row(String(localized: "Event"), true)
            row(String(localized: "Reminder"), false)
                .disabled(locked)
            if locked {
                Divider()
                Text("Anything longer than a day is always an event")
            }
        } label: {
            MenuRow(text: name) {
                if isEvent {
                    // The bar the Calendar leads an event with.
                    Capsule().fill(.secondary).frame(width: 3, height: 16)
                } else {
                    Image(systemName: "checkmark.circle")
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Date type")
        .accessibilityValue(Text(verbatim: name))
    }

    private func row(_ name: String, _ kind: Bool) -> some View {
        Toggle(isOn: Binding(get: { isEvent == kind }, set: { _ in if isEvent != kind { set(kind) } })) {
            Text(verbatim: name)
        }
    }
}

/// How an event repeats: a tap offers the basic rules, then "Custom…",
/// checked while the event's rule is none of them. The weekly and monthly
/// ones name the day they fall on, read off the event's own date. A muted
/// "Repeat" while it does not, as the other rows with nothing set.
struct RepeatField: View {
    let rule: RepeatRule?
    /// The event's `when` on this device's clock.
    let when: String
    let set: (RepeatRule?) -> Void

    @State private var customOpen = false

    private static let basic: [RepeatRule] = [.daily, .weekdays, .weekly, .monthly]
    private var isCustom: Bool { rule.map { !Self.basic.contains($0) } ?? false }

    static func label(_ rule: RepeatRule?, when: String) -> String {
        guard let rule else { return String(localized: "Does not repeat") }
        if rule == .weekdays { return String(localized: "Every weekday") }
        guard let parts = rule.parts, let day = CalDay(stamp: when) else {
            return String(localized: "Custom repeat")
        }
        return RepeatWords.rule(parts, day: day)
    }

    var body: some View {
        let label = Self.label(rule, when: when)
        Menu {
            // Toggles, the menu's checked rows: a tap on the checked one
            // is told too, so "Custom…" opens its rule again.
            row(nil)
            Divider()
            ForEach(Self.basic, id: \.self) { row($0) }
            Divider()
            Toggle("Custom…", isOn: Binding(get: { isCustom }, set: { _ in customOpen = true }))
        } label: {
            MenuRow(text: rule == nil ? String(localized: "Repeat") : label, empty: rule == nil) {
                Image(systemName: "repeat")
            }
        }
        // As written, not in the order of nearness to the finger.
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .accessibilityLabel("Repeat")
        .accessibilityValue(Text(verbatim: label))
        .sheet(isPresented: $customOpen) {
            if let day = CalDay(stamp: when) {
                RepeatCustom(parts: rule?.parts, day: day) { parts in
                    if parts != rule?.parts { set(.custom(rule: parts.rule)) }
                }
            }
        }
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
