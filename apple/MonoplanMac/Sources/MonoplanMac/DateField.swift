// The item panel's planned-date row (`when` and `duration`,
// spec/calendar-plan.md), and its editor: the place row's way of
// working (`PlaceField.swift`) with the web date input's contents and
// layout (`js/web/src/WhenField.tsx`). With no date it is one box, a
// muted "Date". Once a date is set the row splits into the time row's
// two columns: the start day, then, after an arrow, the day the span
// ends on, over the end time. While that is the start day itself (no
// span) the end reads dim: it is implied, not stored. Under the pointer
// a box shows an "x": the start's takes the date off, the end's brings
// the span back onto the start day.
//
// A click on either box opens the system's popover from it (so it can
// pass the window's edge, on the system's surface): a text box, then
//
//   - the offers: what the typed text could mean, a few at most
//     (`DateOffers`, over `WhenPhrase`, as the iOS editor reads it).
//     For the start, Today and Tomorrow until something is typed on an
//     item with no date. The end's are days only, read from the start
//     day once that is ahead of today ("friday" is the Friday the span
//     could end on), with the days it cannot reach left out.
//   - a month calendar (`MonthCalendar`: the mini calendar,
//     `MiniCalView`, as the web's pickers). The box's day is filled,
//     and the highlighted offer's is ringed, the month sliding to it
//     and back, so the offers are seen on the month as they are
//     stepped through. Under the end box the days the span cannot end
//     on are dimmed and dead. A click on a day sets it. A start day keeps the time
//     and the length, so the span moves whole; an end day is the
//     second way to write the stored `duration` (the end time under it
//     is the first): beside a timed start it keeps the end's clock
//     time, beside an all-day one the length counts whole days.
//
// Typing highlights the first offer; Return takes the highlighted row,
// the arrow keys move the highlight; Escape, or a click outside the
// popover, shuts it with the date as it was (the popover's own way).
// Every pick is written at once and shuts the editor.
//
// A press on another pane while the popover is up shuts it and does
// nothing else (`PopoverShield`), as with the place field's list; one
// in the item's panel shuts it and lands.

import AppKit
import MonoplanCore
import MonoplanMacKit
import SwiftUI

struct DateField: View {
    /// `YYYY-MM-DD` or `YYYY-MM-DDTHH:MM`, nil when unset.
    let when: String?
    /// Minutes, nil when unset.
    let duration: Int?
    /// Write the date, or clear it with nil, and what becomes of the
    /// duration in the same call (`Engine.setWhen`).
    let set: (String?, DurationChange) -> Void

    private enum Side { case start, end }

    @State private var query = ""
    /// The box being edited, nil at rest.
    @State private var picking: Side?
    /// The row the arrow keys or the pointer chose; nil for the
    /// default (the first offer once something is typed).
    @State private var chosen: Int?
    /// The pointer is over a box at rest: its "x" shows.
    @State private var hovered: Side?
    @FocusState private var focused: Bool

    private var typed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var timed: Bool { (when?.count ?? 0) >= 16 }
    private var startDay: String? { when.map { String($0.prefix(10)) } }
    /// Days past the start day the span ends on; 0 is the start day.
    private var endOffset: Int { when.map { DateOffers.endOffset(when: $0, duration: duration) } ?? 0 }
    private var endDay: String? {
        startDay.flatMap { DateOffers.shift($0, days: endOffset) }
    }

    var body: some View {
        // Each box is outset by its inset, so 4 pt shows between the
        // two, as on the time row under this one.
        HStack(spacing: PanelBox.inset * 2 + 4) {
            shownStart.popover(isPresented: open(is: .start), arrowEdge: .bottom) { editor(.start) }
            if when != nil {
                shownEnd.popover(isPresented: open(is: .end), arrowEdge: .bottom) { editor(.end) }
            }
        }
        .onChange(of: query) { chosen = nil }
        // The system's popover lets a click outside it through to what
        // is under the pointer; the other fields' lists (the system's
        // suggestions) take it. Take it here too.
        .background(PopoverShield(active: picking != nil, action: finish))
    }

    /// Whether `side`'s popover is up. The system shutting it (a click
    /// elsewhere, Escape) is the editor finishing with nothing taken.
    private func open(is side: Side) -> Binding<Bool> {
        Binding(
            get: { picking == side },
            set: { if !$0, picking == side { finish() } })
    }

    /// The popover's content: the text box, then the offers and the
    /// month. No ground of its own: the popover's is it.
    private func editor(_ side: Side) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            textBox(side)
            Divider()
            dropdown(side)
        }
        .padding(8)
        .frame(width: Self.editorWidth)
    }

    /// The mini calendar's width and the editor's padding.
    private static let editorWidth: CGFloat = 240

    // MARK: Rows

    /// The start at rest: its day, or a muted "Date".
    private var shownStart: some View {
        Button {
            open(.start)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                PanelGlyph(image: NavArt.calendar)
                    .foregroundStyle(when == nil ? .textMuted : .textSecondary)
                    .frame(width: 20)
                Text(verbatim: startDay.map(DateOffers.dayLabel) ?? String(localized: "Date"))
                    .lineLimit(1)
                    .foregroundStyle(when == nil ? .textMuted : .textPrimary)
            }
            .panelBox(filled: false)
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Changes the date"))
        .overlay(alignment: .trailing) {
            if when != nil, hovered == .start {
                clearButton(String(localized: "Remove date")) {
                    // The engine clears the duration with it.
                    set(nil, .keep)
                }
            }
        }
        .onHover { hover(.start, $0) }
    }

    /// The end at rest: the day the span ends on, dim while that is
    /// only the start day again.
    private var shownEnd: some View {
        let label = endDay.map(DateOffers.dayLabel) ?? ""
        return Button {
            open(.end)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "arrow.right")
                    .foregroundStyle(endOffset == 0 ? .textMuted : .textSecondary)
                    .frame(width: 20)
                Text(verbatim: label)
                    .lineLimit(1)
                    .foregroundStyle(endOffset == 0 ? .textMuted : .textPrimary)
            }
            .panelBox(filled: false)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("End date"))
        .accessibilityValue(Text(verbatim: label))
        .overlay(alignment: .trailing) {
            if endOffset > 0, hovered == .end {
                clearButton(String(localized: "Remove end date"), action: removeEnd)
            }
        }
        .onHover { hover(.end, $0) }
    }

    /// The "x" at a box's trailing edge.
    private func clearButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.textSecondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverCircle()
        .help(label)
        .accessibilityLabel(Text(verbatim: label))
    }

    private func hover(_ side: Side, _ inside: Bool) {
        if inside {
            hovered = side
        } else if hovered == side {
            hovered = nil
        }
    }

    @ViewBuilder
    private func textBox(_ side: Side) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Group {
                switch side {
                case .start: PanelGlyph(image: NavArt.calendar)
                case .end: Image(systemName: "arrow.right")
                }
            }
            .foregroundStyle(.textSecondary)
            .frame(width: 20)
            Group {
                switch side {
                case .start:
                    TextField("Type a date: fri 3pm", text: $query)
                case .end:
                    // The stored day stays in sight, dim, until typed
                    // over, as the time fields' does.
                    TextField(text: $query, prompt: Text(verbatim: endDay.map(DateOffers.dayLabel) ?? "")) {
                        Text("End date")
                    }
                }
            }
            .textFieldStyle(.plain)
            .autocorrectionDisabled()
            .focused($focused)
            .onSubmit(submit)
            .onExitCommand(perform: finish)
            .onKeyPress(.downArrow) { step(1) }
            .onKeyPress(.upArrow) { step(-1) }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        // A turn after the popover appears, once its window can take
        // the caret.
        .onAppear { DispatchQueue.main.async { focused = true } }
    }

    /// The offers, then the month.
    private func dropdown(_ side: Side) -> some View {
        let rows = rows
        let highlight = highlight(in: rows)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                DateRow(offer: row, highlighted: highlight == index) { pick(row) }
                    .onHover { if $0 { chosen = index } }
            }
            if rows.isEmpty, !typed.isEmpty {
                Text("No date in that yet")
                    .foregroundStyle(.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
            }
            if !rows.isEmpty || !typed.isEmpty {
                Divider().padding(.vertical, 4)
            }
            MonthCalendar(
                selected: side == .end ? endDay : startDay,
                preview: highlight.map { String(rows[$0].when.prefix(10)) },
                disabled: side == .end ? endDisabled : nil
            ) { pickDay($0) }
                .fixedSize()
                .frame(maxWidth: .infinity)
                .accessibilityLabel(Text("Calendar"))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Offers

    private var rows: [DateOffers.Offer] {
        guard picking == .end, let when else {
            return DateOffers.offers(
                typed: typed, current: when, today: DateOffers.today(), tomorrow: DateOffers.today(plus: 1))
        }
        return DateOffers.endOffers(typed: typed, when: when, duration: duration)
    }

    /// The row Return takes: the chosen one, else the first once
    /// something is typed.
    private func highlight(in rows: [DateOffers.Offer]) -> Int? {
        if let chosen, rows.indices.contains(chosen) { return chosen }
        return typed.isEmpty || rows.isEmpty ? nil : 0
    }

    /// The days the span cannot end on: before the start, the start
    /// day itself where the end's time is not past the start's, past
    /// the register's ceiling (`WhenSpan.endLength`).
    private var endDisabled: ((CalDay) -> Bool)? {
        guard let when, let start = CalDay(stamp: when) else { return nil }
        let duration = duration
        return { WhenSpan.endLength(when: when, duration: duration, offset: $0.ordinal - start.ordinal) == nil }
    }

    private func step(_ by: Int) -> KeyPress.Result {
        let rows = rows
        guard !rows.isEmpty else { return .ignored }
        let from = highlight(in: rows)
        chosen = max(0, min(rows.count - 1, from.map { $0 + by } ?? (by > 0 ? 0 : rows.count - 1)))
        return .handled
    }

    private func submit() {
        let rows = rows
        if let highlight = highlight(in: rows) {
            pick(rows[highlight])
        } else if typed.isEmpty {
            finish()
        }
        // Text that names no date stays up to be fixed.
    }

    private func pick(_ offer: DateOffers.Offer) {
        if picking == .end {
            _ = pickEnd(String(offer.when.prefix(10)))
            return
        }
        // Going between all-day and timed the old length no longer
        // applies: an hour beside a time, a single day without one.
        let nowTimed = offer.when.count >= 16
        var change = DurationChange.keep
        if when != nil, nowTimed != timed { change = nowTimed ? .minutes(minutes: 60) : .clear }
        set(offer.when, change)
        finish()
    }

    /// A day clicked on the month. The box's own day shuts the editor
    /// and changes nothing.
    private func pickDay(_ day: String) {
        if picking == .end {
            if !pickEnd(day) { NSSound.beep() }
            return
        }
        // The time of day and the length stay: the span moves whole.
        if day != startDay {
            set(day + (when.map { String($0.dropFirst(10).prefix(6)) } ?? ""), .keep)
        }
        finish()
    }

    /// The span ends on `day`, if it can.
    private func pickEnd(_ day: String) -> Bool {
        guard let when, let startDay, let offset = DateOffers.days(from: startDay, to: day),
              let length = DateOffers.endLength(when: when, duration: duration, offset: offset)
        else { return false }
        if offset != endOffset {
            set(when, length > 0 ? .minutes(minutes: UInt32(length)) : .clear)
        }
        finish()
        return true
    }

    /// The end's "x": the span back onto the start day.
    private func removeEnd() {
        guard let when else { return }
        let length = DateOffers.sameDayLength(when: when, duration: duration)
        set(when, length > 0 ? .minutes(minutes: UInt32(length)) : .clear)
    }

    /// A box takes the caret: a fresh editor, whichever was open.
    private func open(_ side: Side) {
        query = ""
        chosen = nil
        picking = side
    }

    /// Back to the row as it was: no text, no list.
    private func finish() {
        query = ""
        chosen = nil
        picking = nil
        focused = false
    }
}

/// What typed text could mean as a date, likeliest first: the iOS
/// editor's rule (`ItemDateEditor.offers`) plus the web's repeats
/// (`dateSuggest.ts`).
enum DateOffers {
    struct Offer: Equatable {
        /// `YYYY-MM-DD` or `YYYY-MM-DDTHH:MM`.
        let when: String
        /// The standing ones' name ("Today").
        var name: String?
    }

    /// Rows shown at most.
    static let limit = 5

    /// The standing two (Today, Tomorrow: both with nothing typed on an
    /// item with no date, then only those the text is the start of),
    /// each keeping the item's time of day; then what the text reads
    /// as. A weekday that is the only reading comes with the two after
    /// it ("friday": the next three Fridays).
    static func offers(typed: String, current: String?, today: String, tomorrow: String) -> [Offer] {
        let time = current.map { $0.count >= 16 ? String($0.dropFirst(10).prefix(6)) : "" } ?? ""
        let word = typed.lowercased()
        var offers = [(String(localized: "Today"), today), (String(localized: "Tomorrow"), tomorrow)]
            .filter { word.isEmpty ? current == nil : $0.0.lowercased().hasPrefix(word) }
            .map { Offer(when: $0.1 + time, name: $0.0) }
        guard let phrase = WhenPhrase.find(in: typed) else { return offers }
        var readings = phrase.readings(over: current, today: today)
        if readings.count == 1, namesWeekday(phrase.text) {
            readings += [7, 14].compactMap { shift(readings[0], days: $0) }
        }
        for when in readings where !offers.contains(where: { $0.when == when }) {
            offers.append(Offer(when: when))
        }
        return Array(offers.prefix(limit))
    }

    /// The Gregorian calendar the register is written in, at the
    /// device's time zone and with its week (first day, names).
    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = .current
        calendar.timeZone = .current
        return calendar
    }

    /// `YYYY-MM-DD`.
    static func day(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func today(plus days: Int = 0, now: Date = Date()) -> String {
        day(calendar.date(byAdding: .day, value: days, to: now) ?? now)
    }

    /// `when` moved on by whole days, its time of day kept.
    static func shift(_ when: String, days: Int) -> String? {
        let calendar = calendar
        guard let date = Agenda.start(of: String(when.prefix(10)), calendar: calendar),
              let moved = calendar.date(byAdding: .day, value: days, to: date)
        else { return nil }
        return day(moved) + when.dropFirst(10)
    }

    /// The phrase has a weekday's name in it, in either grammar.
    static func namesWeekday(_ phrase: String) -> Bool {
        fold(phrase).split(whereSeparator: { !$0.isLetter }).contains { weekdays.contains(String($0)) }
    }

    /// Case and accents folded, so "miercoles" finds "miércoles".
    private static func fold(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
    }

    /// Weekday names, English and Spanish, and English's three-letter
    /// ones. Spanish's short ones are left out: "mar" is also March.
    private static let weekdays: Set<String> = {
        var words = Set(["mon", "tue", "tues", "wed", "thu", "thur", "thurs", "fri", "sat", "sun"])
        for identifier in ["en", "es"] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = Locale(identifier: identifier)
            words.formUnion(calendar.weekdaySymbols.map(fold))
        }
        return words
    }()
    // MARK: The end day (`WhenSpan`, shared with the iOS editor)

    static func dayLabel(_ day: String) -> String { WhenSpan.dayLabel(day, calendar: calendar) }

    static func days(from: String, to: String) -> Int? {
        WhenSpan.days(from: from, to: to, calendar: calendar)
    }

    static func endOffset(when: String, duration: Int?) -> Int {
        WhenSpan.endOffset(when: when, duration: duration)
    }

    static func endLength(when: String, duration: Int?, offset: Int) -> Int? {
        WhenSpan.endLength(when: when, duration: duration, offset: offset)
    }

    static func sameDayLength(when: String, duration: Int?) -> Int {
        WhenSpan.sameDayLength(when: when, duration: duration)
    }

    /// What typed text could mean as the day a span ends on: days
    /// only, read from the start day once that is ahead of today, the
    /// days the register cannot reach left out. A weekday comes with
    /// the two after it, as the start's.
    static func endOffers(typed: String, when: String, duration: Int?, now: Date = Date()) -> [Offer] {
        let startDay = String(when.prefix(10))
        return dayOffers(typed: typed, from: startDay, now: now) { day in
            guard let offset = days(from: startDay, to: day) else { return false }
            return endLength(when: when, duration: duration, offset: offset) != nil
        }
    }

    /// What typed text could mean as a day on or after `startDay`: days
    /// only, read from that day once it is ahead of today, those not
    /// `allowed` left out. A weekday comes with the two after it.
    static func dayOffers(
        typed: String, from startDay: String, now: Date = Date(), allowed: (String) -> Bool
    ) -> [Offer] {
        var reference = now
        if let start = Agenda.start(of: startDay, calendar: calendar), start > now { reference = start }
        guard let phrase = WhenPhrase.find(in: typed, now: reference) else { return [] }
        var days = [String(phrase.when.prefix(10))]
        if namesWeekday(phrase.text) {
            days += [7, 14].compactMap { shift(days[0], days: $0) }
        }
        var offers: [Offer] = []
        for day in days where allowed(day) && !offers.contains(where: { $0.when == day }) {
            offers.append(Offer(when: day))
        }
        return Array(offers.prefix(limit))
    }
}

/// One row of the list: an offer (its name when it has one, the date
/// at the far edge).
struct DateRow: View {
    let offer: DateOffers.Offer
    let highlighted: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // The date at the trailing edge on every row, so they
                // read as one column.
                if let name = offer.name {
                    Text(verbatim: name).lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(verbatim: Self.text(offer.when))
                    .foregroundStyle(offer.name == nil ? .textPrimary : .textSecondary)
                    .lineLimit(1)
            }
            .foregroundStyle(.textPrimary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                // A tint, not a surface: the row is on the popover's
                // material.
                highlighted ? Color(nsColor: PaneColor.glassShade) : .clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// "Friday 20 Nov", with its time after it when it has one.
    static func text(_ when: String) -> String {
        let day = ItemPanel.dayText(String(when.prefix(10)))
        return ItemPanel.timeText(when).map { "\(day) \($0)" } ?? day
    }
}

/// The month under the offers: the mini calendar (`MiniCalView`), the
/// one the web's date pickers show. It keeps nothing itself: the box's
/// day is filled, the highlighted offer's ringed (the month pages to it
/// and back), the days the box cannot take are dimmed and dead.
struct MonthCalendar: NSViewRepresentable {
    /// The box's day, `YYYY-MM-DD`; nil while it has none.
    let selected: String?
    /// The highlighted offer's day.
    let preview: String?
    /// Days that cannot be picked; nil when every day can.
    let disabled: ((CalDay) -> Bool)?
    /// A day was clicked.
    let pick: (_ day: String) -> Void

    func makeNSView(context: Context) -> MiniCalView {
        let view = MiniCalView(calendar: DateOffers.calendar)
        view.setContentHuggingPriority(.required, for: .vertical)
        view.setContentHuggingPriority(.required, for: .horizontal)
        apply(to: view)
        return view
    }

    func updateNSView(_ view: MiniCalView, context: Context) { apply(to: view) }

    /// The view never takes the keyboard (`takesKeys` is off): a click
    /// on it leaves the caret in the text box over it.
    private func apply(to view: MiniCalView) {
        view.onPick = { pick($0.stamp) }
        view.update {
            $0.setDisabledDays(disabled)
            $0.setSelectedDay(selected.flatMap(CalDay.init(stamp:)))
            $0.setPreviewDay(preview.flatMap(CalDay.init(stamp:)))
        }
    }
}

/// While `active`, a mouse press in this view's window on a pane other
/// than the one the view is in calls `action` and goes no further: the
/// first click away from an open popover shuts it and does nothing
/// else. A press in the view's own pane, in the toolbar or in another
/// window (the popover's) is left alone.
struct PopoverShield: NSViewRepresentable {
    let active: Bool
    let action: () -> Void

    func makeNSView(context: Context) -> Shield { Shield() }

    func updateNSView(_ view: Shield, context: Context) {
        view.action = action
        view.active = active
    }

    static func dismantleNSView(_ view: Shield, coordinator: ()) {
        view.active = false
    }

    final class Shield: NSView {
        var action: () -> Void = {}
        var active = false {
            didSet { if active != oldValue { active ? start() : stop() } }
        }
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stop() } else if active { start() }
        }

        private func start() {
            guard monitor == nil, window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] event in
                guard let self, self.takes(event) else { return event }
                self.action()
                return nil
            }
        }

        private func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        /// The press is on the window's split, outside this view's pane.
        private func takes(_ event: NSEvent) -> Bool {
            guard let window, event.window === window else { return false }
            // This view's pane: its ancestor that the split arranges.
            var pane: NSView = self
            while let parent = pane.superview, !(parent is NSSplitView) { pane = parent }
            guard let split = pane.superview,
                  let frame = window.contentView?.superview,
                  let hit = frame.hitTest(frame.convert(event.locationInWindow, from: nil))
            else { return false }
            return hit.isDescendant(of: split) && !hit.isDescendant(of: pane)
        }
    }
}
