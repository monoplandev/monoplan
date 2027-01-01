// The custom repeat editor (spec/events-plan.md "Custom rules"), the
// web's `RepeatCustom.tsx`, in a popover on the repeat row: how many
// days, weeks, months or years apart, on which weekdays or which day of
// the month, and when it ends. It edits a draft: Done writes the whole
// rule at once, so it is one undo step, and Cancel, Escape and a click
// away write nothing.
//
// The end's day and its number of times show with neither set too:
// picking a day, or typing a number, is what sets that end. The day is
// edited as the item's own date is (`DateField.swift`): a box opening a
// popover with a text box, its offers and the month.

import AppKit
import MonoplanMacKit
import SwiftUI

struct RepeatCustom: View {
    /// The event's own day.
    let day: CalDay
    let done: (RepeatParts) -> Void
    let cancel: () -> Void

    /// The rule as it was: the day it names stays on offer.
    private let initial: RepeatParts
    @State private var draft: RepeatParts
    @State private var intervalText: String
    @State private var countText: String
    @State private var pickingEnd = false

    private static let width: CGFloat = 248
    /// The number of times first offered.
    private static let defaultCount = 10

    /// `parts` is the rule to start from; nil is every week.
    init(
        parts: RepeatParts?, day: CalDay, done: @escaping (RepeatParts) -> Void, cancel: @escaping () -> Void
    ) {
        self.day = day
        self.done = done
        self.cancel = cancel
        var parts = parts ?? RepeatParts(unit: .week)
        initial = parts
        if parts.days == nil { parts.days = [RepeatParts.weekday(of: day)] }
        _draft = State(initialValue: parts)
        _intervalText = State(initialValue: String(parts.interval))
        if case .count(let count) = parts.end {
            _countText = State(initialValue: String(count))
        } else {
            _countText = State(initialValue: "")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            every
            Divider()
            if draft.unit == .week {
                weekdays
                Divider()
            } else if draft.unit != .day {
                monthDays
                Divider()
            }
            ends
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button("Done") { done(result) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!valid)
            }
        }
        .frame(width: Self.width)
        .padding(14)
    }

    // MARK: The draft

    private var valid: Bool {
        guard Self.number(intervalText, upTo: RepeatParts.maxInterval) != nil else { return false }
        if case .count = draft.end { return Self.number(countText, upTo: RepeatParts.maxCount) != nil }
        return true
    }

    private var result: RepeatParts {
        var out = draft
        out.month = month(of: draft.on)
        return out.stored(for: day)
    }

    /// A whole number from 1, or nil.
    private static func number(_ text: String, upTo most: Int) -> Int? {
        Int(text.trimmingCharacters(in: .whitespaces)).flatMap { (1...most).contains($0) ? $0 : nil }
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
        let today = CalDay(stamp: DateOffers.today()) ?? day
        return max(day, today).shifted(months: draft.unit == .day || draft.unit == .week ? 3 : 12)
    }

    private func setEnd(_ end: RepeatParts.End) {
        draft.end = end
        if case .count(let count) = end { countText = String(count) } else { countText = "" }
    }

    // MARK: Rows

    private var every: some View {
        HStack(spacing: 8) {
            Text("Every")
            TextField(
                "Every",
                text: Binding(
                    get: { intervalText },
                    set: {
                        intervalText = $0
                        if let n = Self.number($0, upTo: RepeatParts.maxInterval) { draft.interval = n }
                    })
            )
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .frame(width: 52)
            Picker("Unit", selection: $draft.unit) {
                ForEach(RepeatParts.Unit.allCases, id: \.self) { unit in
                    Text(verbatim: RepeatWords.unit(unit, draft.interval)).tag(unit)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
        }
    }

    /// From Monday, as the rule's weeks are on every device.
    private var weekdays: some View {
        HStack(spacing: 0) {
            ForEach(0..<7, id: \.self) { weekday in
                if weekday > 0 { Spacer(minLength: 0) }
                let on = draft.days?.contains(weekday) ?? false
                Button {
                    toggle(weekday)
                } label: {
                    Text(verbatim: RepeatWords.weekday(weekday, .narrow))
                        .font(.callout)
                        .foregroundStyle(on ? .surface1 : .textSecondary)
                        .frame(width: 28, height: 28)
                        // Off, a tint and not a surface: it is on the
                        // popover's material.
                        .background(on ? Color.accent : Color(nsColor: PaneColor.glassShade), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: RepeatWords.weekday(weekday, .long)))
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
        VStack(alignment: .leading, spacing: 6) {
            ForEach(monthOffers, id: \.self) { on in
                RadioButton(
                    title: RepeatWords.monthDay(
                        RepeatParts(unit: draft.unit, on: on, month: month(of: on)), day: day),
                    on: draft.on == on
                ) {
                    draft.on = on
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Day of the month")
    }

    private var ends: some View {
        VStack(alignment: .leading, spacing: 6) {
            RadioButton(title: String(localized: "Continues indefinitely"), on: draft.end == .never) {
                setEnd(.never)
            }
            HStack(spacing: 8) {
                RadioButton(title: String(localized: "Ends on"), on: until != nil) {
                    setEnd(.until(defaultUntil))
                }
                endDay
            }
            HStack(spacing: 8) {
                RadioButton(title: String(localized: "Ends after"), on: counted) {
                    setEnd(.count(Self.defaultCount))
                }
                TextField(
                    text: Binding(
                        get: { countText },
                        // Told of the text it already has as it takes
                        // and gives up the caret, which picks nothing.
                        set: {
                            guard $0 != countText else { return }
                            countText = $0
                            if let n = Self.number($0, upTo: RepeatParts.maxCount) { draft.end = .count(n) }
                        }),
                    prompt: Text(verbatim: String(Self.defaultCount))
                ) {
                    Text("Number of times")
                }
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(width: 52)
                Text(
                    verbatim: draft.end == .count(1) ? String(localized: "time") : String(localized: "times"))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Ends")
    }

    private var until: CalDay? {
        if case .until(let day) = draft.end { return day }
        return nil
    }

    private var counted: Bool {
        if case .count = draft.end { return true }
        return false
    }

    /// The last day, in a box that looks as the number fields by it do,
    /// with a placeholder while none is set. A click opens its editor,
    /// where it is typed.
    private var endDay: some View {
        Button {
            pickingEnd = true
        } label: {
            FieldFace(text: until.map { RepeatWords.date($0) } ?? "", placeholder: String(localized: "Date"))
                .frame(maxWidth: .infinity)
                // The button's to take, not the field's.
                .allowsHitTesting(false)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("End date"))
        .accessibilityValue(Text(verbatim: until.map { RepeatWords.date($0) } ?? ""))
        .popover(isPresented: $pickingEnd, arrowEdge: .bottom) {
            RepeatEndEditor(start: day, until: until, offered: defaultUntil) {
                setEnd(.until($0))
                pickingEnd = false
            } cancel: {
                pickingEnd = false
            }
        }
    }
}

/// The last day's editor: a text box, the days it could mean, and the
/// month, as the item's end date has (`DateField`). No day before the
/// event's own is on offer.
private struct RepeatEndEditor: View {
    let start: CalDay
    let until: CalDay?
    /// With no end set, the month opens on this one, ringed.
    let offered: CalDay
    let pick: (CalDay) -> Void
    let cancel: () -> Void

    @State private var query = ""
    /// The row the arrow keys or the pointer chose; nil for the first.
    @State private var chosen: Int?
    @FocusState private var focused: Bool

    private var typed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var rows: [DateOffers.Offer] {
        DateOffers.dayOffers(typed: typed, from: start.stamp) { [start] in
            CalDay(stamp: $0).map { $0 >= start } ?? false
        }
    }

    var body: some View {
        let rows = rows
        let highlight = rows.isEmpty ? nil : min(chosen ?? 0, rows.count - 1)
        VStack(alignment: .leading, spacing: 4) {
            TextField(text: $query, prompt: Text(verbatim: RepeatWords.date(until ?? offered))) {
                Text("End date")
            }
            .textFieldStyle(.plain)
            .autocorrectionDisabled()
            .focused($focused)
            .onSubmit {
                if let highlight {
                    take(rows[highlight].when)
                } else if typed.isEmpty {
                    cancel()
                }
            }
            .onExitCommand(perform: cancel)
            .onKeyPress(.downArrow) { step(1, from: highlight, of: rows.count) }
            .onKeyPress(.upArrow) { step(-1, from: highlight, of: rows.count) }
            .padding(4)
            // A turn after the popover appears, once its window can take
            // the caret.
            .onAppear { DispatchQueue.main.async { focused = true } }
            Divider()
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                DateRow(offer: row, highlighted: highlight == index) { take(row.when) }
                    .onHover { if $0 { chosen = index } }
            }
            if rows.isEmpty, !typed.isEmpty {
                Text("No date in that yet")
                    .foregroundStyle(.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
            }
            if !typed.isEmpty { Divider() }
            MonthCalendar(
                selected: until?.stamp,
                preview: highlight.map { rows[$0].when } ?? (until == nil ? offered.stamp : nil),
                disabled: { [start] in $0 < start }
            ) { take($0) }
                .fixedSize()
                .frame(maxWidth: .infinity)
                .accessibilityLabel(Text("Calendar"))
        }
        .padding(8)
        .frame(width: 240)
        .onChange(of: query) { chosen = nil }
    }

    private func take(_ stamp: String) {
        if let day = CalDay(stamp: stamp) { pick(day) }
    }

    private func step(_ by: Int, from: Int?, of count: Int) -> KeyPress.Result {
        guard let from else { return .ignored }
        chosen = max(0, min(count - 1, from + by))
        return .handled
    }
}

/// The face of the system's text field, rounded as `.roundedBorder` is:
/// it shows its text and takes neither the caret nor the Tab key.
private struct FieldFace: NSViewRepresentable {
    let text: String
    let placeholder: String

    func makeNSView(context: Context) -> NSTextField {
        let field = Face()
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.isEditable = false
        field.isSelectable = false
        field.drawsBackground = true
        field.backgroundColor = .textBackgroundColor
        field.lineBreakMode = .byTruncatingTail
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setAccessibilityElement(false)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        field.stringValue = text
        field.placeholderString = placeholder
    }

    private final class Face: NSTextField {
        override func resetCursorRects() { addCursorRect(bounds, cursor: .iBeam) }
    }
}

/// The system's radio button, on its own: a SwiftUI radio group cannot
/// hold a field beside one of its choices.
private struct RadioButton: NSViewRepresentable {
    let title: String
    let on: Bool
    let pick: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(
            radioButtonWithTitle: title, target: context.coordinator, action: #selector(Coordinator.press))
        button.lineBreakMode = .byTruncatingTail
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.pick = pick
        button.title = title
        button.state = on ? .on : .off
    }

    @MainActor final class Coordinator: NSObject {
        var pick: () -> Void = {}
        @objc func press() { pick() }
    }
}
