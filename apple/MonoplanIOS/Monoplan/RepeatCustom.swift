// The custom repeat editor (spec/events-plan.md "Custom rules"), the
// web's `RepeatCustom.tsx` and the Mac's, as a sheet over the date's
// page: how many days, weeks, months or years apart, on which weekdays or
// which day of the month, and when it ends. It edits a draft, so it has a
// time sheet's bar: the tick writes the whole rule at once, one undo
// step, and the cross, or a drag down, writes nothing.

import MonoplanMacKit
import SwiftUI

struct RepeatCustom: View {
    /// The event's own day.
    let day: CalDay
    let done: (RepeatParts) -> Void

    /// The rule as it was: the day it names stays on offer.
    private let initial: RepeatParts
    @State private var draft: RepeatParts
    @State private var countText: String
    @FocusState private var counting: Bool
    @Environment(\.dismiss) private var dismiss

    /// The number of times first offered.
    private static let defaultCount = 10

    /// `parts` is the rule to start from; nil is every week.
    init(parts: RepeatParts?, day: CalDay, done: @escaping (RepeatParts) -> Void) {
        self.day = day
        self.done = done
        var parts = parts ?? RepeatParts(unit: .week)
        initial = parts
        if parts.days == nil { parts.days = [RepeatParts.weekday(of: day)] }
        _draft = State(initialValue: parts)
        if case .count(let count) = parts.end {
            _countText = State(initialValue: String(count))
        } else {
            _countText = State(initialValue: String(Self.defaultCount))
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section { every }
                if draft.unit == .week {
                    Section { weekdays }
                } else if draft.unit != .day {
                    Section { monthDays }
                }
                Section { ends }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark", role: .confirm) {
                        done(result)
                        dismiss()
                    }
                    .disabled(!valid)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    // MARK: The draft

    /// The typed number of times; nil when it is not one a rule can have.
    private var typedCount: Int? {
        Int(countText.trimmingCharacters(in: .whitespaces))
            .flatMap { (1...RepeatParts.maxCount).contains($0) ? $0 : nil }
    }

    private var valid: Bool { !counted || typedCount != nil }

    private var result: RepeatParts {
        var out = draft
        out.month = month(of: draft.on)
        return out.stored(for: day)
    }

    /// The event's date, its weekday's places in the month, and the
    /// rule's own when the date has moved off it since.
    private var monthOffers: [RepeatParts.NthWeekday?] {
        let own = RepeatParts.monthWeekdays(of: day)
        let kept = initial.on.map { own.contains($0) ? [] : [$0] } ?? []
        return [nil] + own + kept
    }

    private func month(of on: RepeatParts.NthWeekday?) -> Int {
        on != nil && on == initial.on ? initial.month ?? day.month : day.month
    }

    /// The end day first offered: three months on, or a year for the
    /// longer steps.
    private var defaultUntil: CalDay {
        let today = CalDay(stamp: WhenText.today()) ?? day
        return max(day, today).shifted(months: draft.unit == .day || draft.unit == .week ? 3 : 12)
    }

    private var until: CalDay? {
        if case .until(let day) = draft.end { return day }
        return nil
    }

    private var counted: Bool {
        if case .count = draft.end { return true }
        return false
    }

    // MARK: Rows

    /// "Every 2 weeks", on two wheels.
    private var every: some View {
        HStack(spacing: 0) {
            Text("Every")
            Picker("Every", selection: $draft.interval) {
                ForEach(1...RepeatParts.maxInterval, id: \.self) { Text(verbatim: "\($0)").tag($0) }
            }
            .pickerStyle(.wheel)
            .labelsHidden()
            Picker("Unit", selection: $draft.unit) {
                ForEach(RepeatParts.Unit.allCases, id: \.self) { unit in
                    Text(verbatim: RepeatWords.unit(unit, draft.interval)).tag(unit)
                }
            }
            .pickerStyle(.wheel)
            .labelsHidden()
        }
        .frame(height: 130)
    }

    /// From Monday, as the rule's weeks are on every device.
    private var weekdays: some View {
        HStack(spacing: 0) {
            ForEach(0..<7, id: \.self) { weekday in
                let on = draft.days?.contains(weekday) ?? false
                Button {
                    toggle(weekday)
                } label: {
                    Text(verbatim: RepeatWords.weekday(weekday, .narrow))
                        .foregroundStyle(on ? AnyShapeStyle(Color(.systemBackground)) : AnyShapeStyle(.secondary))
                        .frame(width: 36, height: 36)
                        .background(on ? Color.primary : Color(.tertiarySystemFill), in: Circle())
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: RepeatWords.weekday(weekday, .long)))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Days of the week")
    }

    /// The last weekday left cannot be turned off: a week has to have
    /// one.
    private func toggle(_ weekday: Int) {
        var days = draft.days ?? []
        if !days.contains(weekday) {
            days.insert(weekday)
        } else if days.count > 1 {
            days.remove(weekday)
        }
        draft.days = days
    }

    private var monthDays: some View {
        ForEach(monthOffers, id: \.self) { on in
            choice(
                RepeatWords.monthDay(RepeatParts(unit: draft.unit, on: on, month: month(of: on)), day: day),
                on: draft.on == on
            ) {
                draft.on = on
            }
        }
    }

    /// The three ends. The day and the number of times show in the row of
    /// the end that is picked.
    @ViewBuilder
    private var ends: some View {
        choice(String(localized: "Continues indefinitely"), on: draft.end == .never) { setEnd(.never) }
        choice(String(localized: "Ends on"), on: until != nil) { setEnd(.until(defaultUntil)) }
        if let until {
            DatePicker(
                "End date",
                selection: Binding(
                    get: { WhenText.date(until.stamp) ?? Date() },
                    set: { if let day = CalDay(stamp: WhenText.day($0)) { draft.end = .until(day) } }),
                in: (WhenText.date(day.stamp) ?? .distantPast)...,
                displayedComponents: .date
            )
            .environment(\.calendar, WhenText.calendar)
        }
        choice(String(localized: "Ends after"), on: counted) {
            setEnd(.count(typedCount ?? Self.defaultCount))
            counting = true
        }
        if counted {
            HStack(spacing: 8) {
                Text("Number of times")
                Spacer(minLength: 8)
                TextField(text: $countText, prompt: Text(verbatim: String(Self.defaultCount))) {
                    Text("Number of times")
                }
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .focused($counting)
                .frame(width: 80)
                .onChange(of: countText) { if let typedCount { draft.end = .count(typedCount) } }
            }
        }
    }

    private func setEnd(_ end: RepeatParts.End) {
        if case .count(let count) = end { countText = String(count) } else { counting = false }
        draft.end = end
    }

    /// One of a section's choices, the picked one checked. A tap on the
    /// picked one leaves it be.
    private func choice(_ title: String, on: Bool, pick: @escaping () -> Void) -> some View {
        Button {
            if !on { withAnimation { pick() } }
        } label: {
            HStack(spacing: 8) {
                Text(verbatim: title).frame(maxWidth: .infinity, alignment: .leading)
                if on { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
