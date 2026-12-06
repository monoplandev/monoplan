// The item page's planned date (`when` and `duration`,
// spec/calendar-plan.md). On the item it is one row (`ItemDateField`),
// or, while a date read out of the title waits on an answer, the
// question in its place (`suggestion`);
// its button brings the editor up as a sheet over the item
// (`ItemDateEditor`): the date's boxes (start day, end day, start time,
// end time, as the Mac panel's rows). A tap on a box opens its picker
// under the boxes, in the same sheet: a month calendar with a text
// box that reads a typed date ("fri 3pm") and offers what it means, a
// time wheel, or the zones' list. Nothing in the editor has a tick or
// a cross: every pick is written as it is made (`item set --when /
// --duration`), and a drag down puts the editor away. Dates are
// wall-clock strings, never instants: floating, unless the time is
// fixed to a zone (the box under the times, spec/calendar-plan.md
// "Fixed instants"), and then the editor's boxes read and write that
// zone's clock, the one place the app does.

import MonoplanCore
import MonoplanMacKit
import SwiftUI

/// The date as a row on the item: its value, or "Date" when unset,
/// muted. With no date the whole row opens the editor and there is no
/// button; once one is set a small round pencil at the trailing edge
/// is the only way in, the row itself display, so changing a date
/// takes a deliberate tap.
///
/// A pending date suggestion (`ItemInfo.pendingSuggestion`: an open
/// item with no date whose title named one) takes the row over, as the
/// web's `WhenSuggestion.tsx` takes the date input's place: the same
/// row in orange, "Suggested: Friday 20 Nov at 08:30", so it is never
/// taken for a set date, with two answers at the trailing edge. The
/// tick makes it the item's date; the cross drops it, and the plain
/// empty row comes back.
struct ItemDateField: View {
    let item: ItemInfo
    let edit: () -> Void
    /// The answer to the pending suggestion: its value, and yes or no.
    let answer: (String, Bool) -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let suggested = item.pendingSuggestion {
                suggestion(suggested)
            } else {
                if let when = item.when {
                    FieldRow("calendar", text: ItemView.rowWhenText(when), note: ItemView.lengthText(item))
                } else {
                    FieldRow("calendar", text: String(localized: "Date"), empty: true)
                }
                if item.when != nil {
                    Spacer(minLength: 8)
                    EditBubble(what: String(localized: "date"), action: edit)
                        .disabled(item.binnedAt != nil)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        .addsOnTap(
            item.when == nil && item.pendingSuggestion == nil && item.binnedAt == nil, what: String(localized: "date"), action: edit)
    }

    @ViewBuilder
    private func suggestion(_ suggested: String) -> some View {
        let label = String(localized: "Suggested: \(ItemView.whenText(suggested))")
        // `FieldRow`'s anatomy, in orange.
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "calendar").frame(width: 24)
            Text(label)
        }
        .foregroundStyle(.orange)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        Spacer(minLength: 8)
        answerBubble("checkmark", String(localized: "Use suggested date")) { answer(suggested, true) }
        answerBubble("xmark", String(localized: "Dismiss suggestion")) { answer(suggested, false) }
    }

    /// One answer, drawn as the row's edit button is (`EditBubble`).
    private func answerBubble(_ systemImage: String, _ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.footnote.weight(.semibold))
                .frame(width: 18, height: 18)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .accessibilityLabel(name)
    }
}

/// The date editor, a sheet that slides up over the item's page: the
/// field's name over the item's, then the date's boxes. There is no
/// tick and no cross: every change is written as it is made, so there
/// is nothing to confirm and nothing to put back, and a drag down
/// closes it.
///
/// The boxes are laid out as the Mac panel's date and time rows
/// (`DateField.swift`) and the web's (`WhenField.tsx`): the start day
/// and, after an arrow, the day the span ends on (dim while that is
/// only the start day again: implied, not stored), and under them the
/// start time ("All day" while it has none) and, beside a time, the
/// end time. The form is whole from the start: with no date the end
/// day and the start time are there, muted, and take no tap until a
/// start day is picked.
///
/// A tap on a box makes it the selected one, outlined, and opens its
/// picker under the boxes, in this sheet (no sheet of its own): a
/// month calendar for a day (`DayPanel`), a time wheel for a time
/// (`TimePanel`). A day tapped is written and the picker closed in
/// one go. A wheel has no such moment: the time is written each time
/// the wheel comes to rest and the picker stays open, and since the
/// wheel always shows some time, opening the start's on an all-day
/// date writes the time it opens on (09:00), which the box's "x" takes
/// off again. A tap on another box moves the picker to it, a tap on
/// the selected one closes it. The selected box shows an "x" when it
/// has something to take off, written at once: the start day's clears
/// the date, the end day's brings the span back onto the start day,
/// the start time's makes the date all-day again. With no date the
/// editor opens on the start day's picker.
///
/// Under the times, beside a time only, is the zone the time is fixed
/// to: its offset on the item's day and its city ("GMT+1 Paris"), a
/// muted "Time zone" while the time is floating. Its picker is a list
/// of zones narrowed by what is typed (`ZonePanel`); a tapped row is
/// written and the list closed. Picking one keeps
/// the digits in the boxes over it, which from then on read and write
/// that zone's clock; its "x" makes the time floating again, at the
/// moment it had, so the boxes go back to the device's clock.
struct ItemDateEditor: View {
    @EnvironmentObject private var model: AppModel
    let ref: ItemRef
    let item: ItemInfo
    /// The selected box, its picker open under the boxes.
    @State private var active: Box?

    enum Box { case start, end, startTime, endTime, zone }

    /// The date as the boxes show and edit it: on the clock of the
    /// zone the time is fixed to, the device's while it is floating.
    private var when: String? { item.when.map { WhenZone.wall($0, zone: item.whenZone) } }

    /// Write a date read on the boxes' clock, so in the item's zone
    /// when it has one (an all-day value drops the zone).
    private func write(_ value: String?, duration: DurationChange = .keep) {
        model.setWhen(ref, when: value.map { WhenZone.fixed($0, zone: item.whenZone) }, duration: duration)
    }

    var body: some View {
        ScrollView {
            editor.padding()
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Date")
        .navigationSubtitle(item.text)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // No date: straight to picking one.
            if item.when == nil { select(.start) }
        }
        .onChange(of: item.when) {
            // Whatever changed it, here or on another device: a box
            // that is no longer there cannot be the selected one.
            guard let active, active != .start else { return }
            if item.when == nil || ((active == .endTime || active == .zone) && !item.isTimed) { self.active = nil }
        }
    }

    private var startDay: String? { when.map { String($0.prefix(10)) } }
    /// Days past the start day the span ends on; 0 is the start day.
    private var endOffset: Int { when.map { WhenSpan.endOffset(when: $0, duration: item.duration) } ?? 0 }
    private var endDay: String? {
        guard let startDay, let first = WhenText.date(startDay),
              let last = WhenText.calendar.date(byAdding: .day, value: endOffset, to: first)
        else { return nil }
        return WhenText.day(last)
    }

    // MARK: Boxes

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 8) {
                // The whole form from the start, date or no date:
                // until there is a start day the boxes after it are
                // there to be seen, muted, and take no tap.
                HStack(spacing: 8) {
                    dateBox(.start)
                    dateBox(.end).waitsForDate(item.when == nil)
                }
                HStack(spacing: 8) {
                    startTimeBox(when).waitsForDate(item.when == nil)
                    if let when, item.isTimed {
                        endTimeBox(when)
                    } else {
                        // The start keeps its half of the row.
                        Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                    }
                }
                // The zone a time is fixed to; an all-day date
                // has none.
                if let when, item.isTimed { zoneBox(when) }
            }
            if let active {
                // A box's picker starts from that box's value.
                picker(active).id(active)
            }
            // Not under the zones' list, some hundreds of rows long.
            if item.when != nil, active != .zone {
                Divider()
                // What the date means: something to do by then, or
                // something that happens then (spec/events-plan.md).
                // A span past one day is an event whatever the switch
                // says: on, and locked until it is one day again.
                let eventLocked = WhenSpan.spansDays(when: item.when, duration: item.duration)
                Toggle(isOn: Binding(
                    get: { item.event || eventLocked },
                    set: { model.setEvent(ref, event: $0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Event")
                        Text("Goes by when its day passes, instead of going overdue.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 36)
                .disabled(eventLocked)
            }
        }
    }

    /// One box: its glyph, what it says, and, while it is the selected
    /// one, an "x" when there is something to take off. A tap anywhere
    /// on it selects it.
    private func fieldBox<Content: View>(
        _ box: Box, _ systemImage: String, clear: (label: String, action: () -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            content().lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            if active == box, let clear {
                Button(action: clear.action) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(clear.label)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(.quaternary.opacity(0.5), in: shape)
        .overlay {
            if active == box { shape.strokeBorder(Color.accentColor, lineWidth: 1.5) }
        }
        .contentShape(shape)
        .onTapGesture { select(box) }
        .accessibilityAddTraits(active == box ? [.isButton, .isSelected] : .isButton)
    }

    /// A day's box, the start's or the end's.
    private func dateBox(_ box: Box) -> some View {
        let isEnd = box == .end
        let day = isEnd ? endDay : startDay
        let dim = day == nil || (isEnd && endOffset == 0)
        var clear: (label: String, action: () -> Void)?
        if isEnd {
            if endOffset > 0 { clear = (String(localized: "Remove end date"), removeEnd) }
        } else if item.when != nil {
            clear = (String(localized: "Clear date"), clearDate)
        }
        return fieldBox(box, isEnd ? "arrow.right" : "calendar", clear: clear) {
            Text(verbatim: day.map(WhenText.dayLabel) ?? (isEnd ? String(localized: "End date") : String(localized: "Date")))
                .foregroundStyle(dim ? .tertiary : .primary)
        }
    }

    private func startTimeBox(_ when: String?) -> some View {
        fieldBox(
            .startTime, "clock",
            clear: item.isTimed ? (String(localized: "Clear time"), clearTime) : nil
        ) {
            if let when, item.isTimed {
                Text(verbatim: String(when.dropFirst(11).prefix(5))).monospacedDigit()
            } else {
                Text("All day").foregroundStyle(.tertiary)
            }
        }
    }

    /// The end time: start + the stored length, a muted "End" while
    /// there is none.
    private func endTimeBox(_ when: String) -> some View {
        fieldBox(.endTime, "arrow.right") {
            if let start = WhenSpan.clock(of: when), let length = item.duration, length > 0 {
                let end = (start + length) % WhenSpan.day
                Text(verbatim: String(format: "%02d:%02d", end / 60, end % 60)).monospacedDigit()
            } else {
                Text("End").foregroundStyle(.tertiary)
            }
        }
    }

    /// The zone the time is fixed to: its offset on the item's day
    /// and its city, a muted "Time zone" while the time is floating.
    private func zoneBox(_ when: String) -> some View {
        fieldBox(
            .zone, "globe",
            clear: item.whenZone != nil ? (String(localized: "Remove time zone"), removeZone) : nil
        ) {
            if let zone = item.whenZone {
                Text(verbatim: Zones.option(zone, day: when).label)
            } else {
                Text("Time zone").foregroundStyle(.tertiary)
            }
        }
    }

    /// A tap on a box: it is the selected one, its picker open under
    /// the boxes; a tap on the selected one closes its picker.
    private func select(_ box: Box) {
        withAnimation(.easeOut(duration: 0.15)) { active = active == box ? nil : box }
        // The wheel shows a time from the start, so that time is the
        // item's from the start (the box's "x" takes it off).
        if active == .startTime, !item.isTimed { setStartTime(startTime) }
    }

    private func close() {
        withAnimation(.easeOut(duration: 0.15)) { active = nil }
    }

    private func clearDate() {
        active = nil
        // The engine clears the duration with it.
        write(nil)
    }

    /// All-day again. The length is kept, so a time put back brings
    /// the end back with it.
    private func clearTime() {
        guard let startDay else { return }
        active = nil
        write(startDay)
    }

    /// The zone's "x": floating again, at the moment it had.
    private func removeZone() {
        active = nil
        model.setWhenZone(ref, zone: nil)
    }

    /// The end day's "x": the span back onto the start day.
    private func removeEnd() {
        guard let when else { return }
        active = nil
        let length = WhenSpan.sameDayLength(when: when, duration: item.duration)
        model.setDuration(ref, minutes: length > 0 ? length : nil)
    }

    // MARK: Pickers

    /// A box's picker, started from the box's value, and what a pick
    /// in it writes.
    @ViewBuilder
    private func picker(_ box: Box) -> some View {
        switch box {
        case .start:
            DayPanel(
                title: String(localized: "Date"), initial: startDay ?? WhenText.today(), range: nil,
                offers: {
                    Self.offers(
                        typed: $0, current: when, today: WhenText.today(), tomorrow: WhenText.today(plus: 1))
                }
            ) { when, offered in
                setStart(when, offered: offered)
                close()
            }
        case .end:
            DayPanel(
                title: String(localized: "End date"), initial: endDay ?? WhenText.today(), range: endRange,
                offers: { typed in
                    when.map { Self.endOffers(typed: typed, when: $0, duration: item.duration) } ?? []
                }
            ) { when, _ in
                setEnd(String(when.prefix(10)))
                close()
            }
        case .startTime:
            TimePanel(title: String(localized: "Start"), initial: startTime) { setStartTime($0) }
        case .endTime:
            TimePanel(title: String(localized: "End"), initial: endTime) { setEndTime($0) }
        case .zone:
            ZonePanel(zone: item.whenZone, day: when ?? WhenText.today()) {
                if $0 != item.whenZone { model.setWhenZone(ref, zone: $0) }
                close()
            }
        }
    }

    /// One offer in a day's picker: a date, and for the standing ones
    /// their name ("Today").
    struct Offer: Equatable {
        let when: String
        var name: String?
    }

    /// The start's offers. The standing two (Today, Tomorrow: both
    /// with nothing typed on an item with no date, none on one with a
    /// date, then only those the text is the start of), each keeping
    /// the item's time of day as a calendar pick does; then what the
    /// text reads as, less any date already offered.
    static func offers(typed: String, current: String?, today: String, tomorrow: String) -> [Offer] {
        let time = current.map { $0.count >= 16 ? String($0.dropFirst(10).prefix(6)) : "" } ?? ""
        let word = typed.lowercased()
        var offers = [(String(localized: "Today"), today), (String(localized: "Tomorrow"), tomorrow)]
            .filter { word.isEmpty ? current == nil : $0.0.lowercased().hasPrefix(word) }
            .map { Offer(when: $0.1 + time, name: $0.0) }
        if let phrase = WhenPhrase.find(in: typed) {
            for when in phrase.readings(over: current, today: today)
            where !offers.contains(where: { $0.when == when }) {
                offers.append(Offer(when: when))
            }
        }
        return offers
    }

    /// The end's offer: the day the text names, read from the start
    /// day once that is ahead of today ("friday" is the Friday the
    /// span could end on), and only if the span can end there.
    static func endOffers(typed: String, when: String, duration: Int?, now: Date = Date()) -> [Offer] {
        let startDay = String(when.prefix(10))
        var reference = now
        if let start = WhenText.date(startDay), start > now { reference = start }
        guard let phrase = WhenPhrase.find(in: typed, now: reference) else { return [] }
        let day = String(phrase.when.prefix(10))
        guard let offset = WhenSpan.days(from: startDay, to: day, calendar: WhenText.calendar),
              WhenSpan.endLength(when: when, duration: duration, offset: offset) != nil
        else { return [] }
        return [Offer(when: day)]
    }

    /// A start day picked. An offer is a whole date:
    /// going between all-day and timed the old length no longer
    /// applies (an hour beside a time, a single day without one). A
    /// day off the calendar keeps the time of day and the length, so
    /// the span moves whole.
    private func setStart(_ picked: String, offered: Bool) {
        guard let when else { return write(picked) }
        if offered {
            let timed = picked.count >= 16
            write(picked, duration: timed == item.isTimed ? .keep : (timed ? .minutes(minutes: 60) : .clear))
        } else if picked != startDay {
            write(picked + when.dropFirst(10).prefix(6))
        }
    }

    /// The span ends on `day`, if it can; a day it cannot reach
    /// changes nothing.
    private func setEnd(_ day: String) {
        guard let when, let startDay,
              let offset = WhenSpan.days(from: startDay, to: day, calendar: WhenText.calendar),
              offset != endOffset,
              let length = WhenSpan.endLength(when: when, duration: item.duration, offset: offset)
        else { return }
        model.setDuration(ref, minutes: length > 0 ? length : nil)
    }

    /// The days the end's calendar offers: from the start day (the
    /// day after, while the end's clock time is not past the start's)
    /// to the one-year ceiling.
    private var endRange: ClosedRange<Date>? {
        guard let when, let startDay, let first = WhenText.date(startDay) else { return nil }
        let calendar = WhenText.calendar
        let from = WhenSpan.endLength(when: when, duration: item.duration, offset: 0) == nil ? 1 : 0
        guard let low = calendar.date(byAdding: .day, value: from, to: first),
              let high = calendar.date(byAdding: .day, value: WhenSpan.maxDuration / WhenSpan.day - 1, to: first)
        else { return nil }
        return low...high
    }

    // MARK: Times

    /// Where the start's wheel opens: the start time, 09:00 on an
    /// all-day date.
    private var startTime: Date {
        guard let when else { return Date() }
        return WhenText.date(item.isTimed ? when : "\(when.prefix(10))T09:00") ?? Date()
    }

    /// Where the end's wheel opens: start + the stored length, an hour
    /// after the start while there is none.
    private var endTime: Date {
        let start = when.flatMap(WhenText.date) ?? Date()
        let length = item.duration.flatMap { $0 > 0 ? $0 : nil } ?? WhenSpan.defaultLength
        return WhenText.calendar.date(byAdding: .minute, value: length, to: start) ?? start
    }

    /// A start time picked. On an all-day date a span of whole days
    /// keeps its last day (`WhenSpan.lengthForTimedStart`).
    private func setStartTime(_ time: Date) {
        guard let startDay else { return }
        var duration = DurationChange.keep
        if !item.isTimed {
            let length = WhenSpan.lengthForTimedStart(item.duration)
            if length != item.duration {
                duration = length.map { .minutes(minutes: UInt32(clamping: $0)) } ?? .clear
            }
        }
        write("\(startDay)T\(WhenText.time(time))", duration: duration)
    }

    /// An end time picked: the length up to it.
    private func setEndTime(_ time: Date) {
        guard let when, item.isTimed else { return }
        let c = WhenText.calendar.dateComponents([.hour, .minute], from: time)
        let end = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        model.setDuration(ref, minutes: Self.length(from: when, toClock: end, was: item.duration))
    }

    /// Minutes of the day a timed `when` starts at.
    static func startClock(_ when: String) -> Int { WhenSpan.clock(of: when) ?? 0 }

    /// The length an end time picked on the clock gives, the web's
    /// rule (spec/calendar-plan.md "UI shows an end time, stores a
    /// length"): the end stays on the day it was already on; an end at
    /// or before the start means the next day.
    static func length(from when: String, toClock end: Int, was duration: Int?) -> Int {
        let length = WhenSpan.endOffset(when: when, duration: duration) * 1440 + end - startClock(when)
        return length > 0 ? length : length + 1440
    }
}

/// A day's picker, open under the date editor's boxes: a text box,
/// the offers for what is typed in it, and a month calendar. A pick
/// is written at once and closes the picker, whether a day tapped on
/// the calendar or an offer's row.
///
/// A date typed as words ("fri 3pm", "tomorrow", "14 nov") is read as
/// it is typed: its readings are rows to tap, the calendar turns to
/// the first one's day, and the keyboard's return takes that first
/// reading. Before anything is typed the rows are whatever the caller
/// offers for nothing (Today and Tomorrow on an item with no date).
private struct DayPanel: View {
    let title: String
    /// The days the calendar offers; nil for any.
    let range: ClosedRange<Date>?
    /// What typed text could mean, likeliest first.
    let offers: (String) -> [ItemDateEditor.Offer]
    /// A pick: an offer (a whole date, maybe with a time) or a day off
    /// the calendar (`YYYY-MM-DD`).
    let commit: (_ when: String, _ offered: Bool) -> Void

    /// The day the calendar shows as picked: the box's, then the first
    /// reading of what is typed.
    @State private var day: Date
    @State private var query = ""
    @FocusState private var typing: Bool

    init(
        title: String, initial: String, range: ClosedRange<Date>?,
        offers: @escaping (String) -> [ItemDateEditor.Offer],
        commit: @escaping (String, Bool) -> Void
    ) {
        self.title = title
        self.range = range
        self.offers = offers
        self.commit = commit
        _day = State(initialValue: WhenText.date(initial) ?? Date())
    }

    private var typed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            typedBox
            offerRows(offers(typed))
            DatePicker(
                title,
                // Only a tap on a day comes through the setter (typed
                // text moves `day` itself), and a tap is the pick.
                selection: Binding(
                    get: { day },
                    set: {
                        day = $0
                        commit(WhenText.day($0), false)
                    }),
                in: range ?? Date.distantPast...Date.distantFuture,
                displayedComponents: .date
            )
            .datePickerStyle(.graphical)
            .labelsHidden()
            .environment(\.calendar, WhenText.calendar)
        }
        .onChange(of: query) {
            // The calendar follows what the text reads as.
            if !typed.isEmpty, let first = offers(typed).first,
               let date = WhenText.date(String(first.when.prefix(10)))
            {
                day = date
            }
        }
    }

    private var typedBox: some View {
        HStack(spacing: 8) {
            Image(systemName: "character.cursor.ibeam").foregroundStyle(.secondary).frame(width: 20)
            TextField("Type a date: fri 3pm", text: $query)
                .focused($typing)
                .submitLabel(.done)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit {
                    // Return takes the first reading; text that names
                    // no date only puts the keyboard away.
                    if !typed.isEmpty, let first = offers(typed).first {
                        commit(first.when, true)
                    } else {
                        typing = false
                    }
                }
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear text")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// The offers, each a row whose tap picks it; a muted line when
    /// the text names no date.
    @ViewBuilder
    private func offerRows(_ rows: [ItemDateEditor.Offer]) -> some View {
        if rows.isEmpty {
            if !typed.isEmpty {
                Text("No date in that yet")
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 36)
            }
        } else {
            ForEach(rows, id: \.when) { offer in
                Button {
                    commit(offer.when, true)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        if let name = offer.name {
                            Text(name)
                            Spacer(minLength: 8)
                            Text(ItemView.whenText(offer.when)).foregroundStyle(.secondary)
                        } else {
                            Text(ItemView.whenText(offer.when))
                            Spacer(minLength: 8)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider()
            }
        }
    }
}

/// A time's picker, open under the date editor's boxes: the system's
/// wheel, the time written each time it comes to rest.
private struct TimePanel: View {
    let title: String
    let commit: (Date) -> Void
    @State private var time: Date

    init(title: String, initial: Date, commit: @escaping (Date) -> Void) {
        self.title = title
        self.commit = commit
        _time = State(initialValue: initial)
    }

    var body: some View {
        DatePicker(
            title,
            selection: Binding(
                get: { time },
                set: {
                    time = $0
                    commit($0)
                }),
            displayedComponents: .hourAndMinute
        )
        .datePickerStyle(.wheel)
        .labelsHidden()
        .frame(maxWidth: .infinity)
    }
}

/// The zone's picker, open under the date editor's boxes: a text box
/// and the zones it names (`Zones` in the Kit: city, id, name or
/// offset, by word prefix), every zone by city with the device's own
/// first while nothing is typed. Each row is the city over the zone's
/// name, its offset on the item's day at the trailing edge, the
/// stored zone's ticked. A tap on a row is the pick.
private struct ZonePanel: View {
    /// The stored zone.
    let zone: String?
    /// The item's day, or its whole `when`: offsets are quoted as of
    /// it.
    let day: String
    let commit: (String) -> Void

    @State private var query = ""
    @FocusState private var typing: Bool

    var body: some View {
        let zones = Zones.suggestions(query, in: Zones.options(day: day), first: Zones.deviceZone())
        VStack(alignment: .leading, spacing: 12) {
            typedBox
            if zones.isEmpty {
                Text("No time zone in that yet")
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 36)
            }
            // Some hundreds of rows while nothing is typed.
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(zones) { option in
                    row(option)
                    Divider()
                }
            }
        }
    }

    private func row(_ option: ZoneOption) -> some View {
        Button {
            commit(option.id)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: option.city)
                    if !option.name.isEmpty {
                        Text(verbatim: option.name).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 8)
                Text(verbatim: option.offset).foregroundStyle(.secondary).monospacedDigit()
                if zone == option.id {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(zone == option.id ? .isSelected : [])
    }

    private var typedBox: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).frame(width: 20)
            TextField("City or time zone", text: $query)
                .focused($typing)
                .submitLabel(.done)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit { typing = false }
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear text")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Floating `when` text to and from `Date`s, always in the Gregorian
/// calendar the format is written in, at the device's time zone.
enum WhenText {
    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = .current
        calendar.timeZone = .current
        return calendar
    }

    static func date(_ when: String) -> Date? { Agenda.start(of: when, calendar: calendar) }

    /// `YYYY-MM-DD`.
    static func day(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// `HH:MM`.
    static func time(_ date: Date) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    static func today(plus days: Int = 0, now: Date = Date()) -> String {
        day(calendar.date(byAdding: .day, value: days, to: now) ?? now)
    }

    /// A day as a narrow box shows it: "Wed 23 Sept".
    static func dayLabel(_ day: String) -> String { WhenSpan.dayLabel(day, calendar: calendar) }
}

private extension View {
    /// A box of the date editor that needs a start day first: muted
    /// and inert until there is one.
    func waitsForDate(_ waiting: Bool) -> some View {
        opacity(waiting ? 0.5 : 1)
            .allowsHitTesting(!waiting)
            .disabled(waiting)
    }
}
