// The item panel's repeat row (spec/events-plan.md "Repeating events"):
// the web's `RepeatField.tsx`, and the rules' words
// (the Kit's `RepeatWords`). The last row of its menu, "Custom…",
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
