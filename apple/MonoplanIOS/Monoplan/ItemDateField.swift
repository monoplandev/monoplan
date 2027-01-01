// The item page's planned date (`when` and `duration`,
// spec/calendar-plan.md). On the item's page it is read, not edited
// (`ItemDateField`): the date said whole in one row (`ItemDateDisplay`:
// the calendar icon, the day or days, the times, the zone), there once
// the item has a date; while a date read out of the title waits on an
// answer, the question in its place (`suggestion`). A tap on the box,
// or on the "Date" pill of an item with no date, pushes the date's own
// page (`ItemDatePage`), where it is edited (`ItemDateEditor`): the
// date's boxes (start day, end day, start time, end time, zone, as
// the Mac panel's rows) as the rows of a grouped form, the event
// switch, and a "Clear date" button by itself at the foot. A tap on a box brings up
// that box's picker alone as
// a small sheet over the page: a month calendar with a text box that
// reads a typed date ("fri 3pm") and offers what it means, a time
// wheel, or the zones' list. No sheet has a title. A day's and the
// zones' are searches: the text box in the bar beside a cross, a pick
// written at once (`item set --when / --duration`) and the sheet
// closed. A wheel has no such moment, so a time's sheet has a tick
// that writes where it rests, and a cross. A sheet only picks: a
// time or a zone is taken off by the cross at the end of its row
// (`ClearCross`), the whole date by "Clear date". Dates are
// wall-clock strings, never instants: floating, unless the time is
// fixed to a zone (the box under the times, spec/calendar-plan.md
// "Fixed instants"), and then the boxes read and write that
// zone's clock, the one place the app does.

import MonoplanCore
import MonoplanMacKit
import SwiftUI

/// The date on the item's page: said whole in one box
/// (`ItemDateDisplay`), a tap on it opening the date's page
/// (`ItemDatePage`); a binned item's is display only.
///
/// A pending date suggestion (`ItemInfo.pendingSuggestion`: an open
/// item with no date whose title named one) takes the box's place, as
/// the web's `WhenSuggestion.tsx` takes the date input's: one
/// row in orange, "Suggested: Friday 20 Nov at 08:30", so it is never
/// taken for a set date, with two answers at the trailing edge. The
/// tick makes it the item's date; the cross drops it.
struct ItemDateField: View {
    let item: ItemInfo
    /// Open the date's page; nil where the date is not to be changed.
    let open: (() -> Void)?
    /// The answer to the pending suggestion: its value, and yes or no.
    let answer: (String, Bool) -> Void

    var body: some View {
        if item.when == nil, let suggested = item.pendingSuggestion {
            HStack(spacing: 8) {
                suggestion(suggested)
            }
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        } else if let when = item.when {
            ItemDateDisplay(
                // On the clock the editor's boxes show.
                when: WhenZone.wall(when, zone: item.whenZone), duration: item.duration,
                zone: item.whenZone,
                event: item.event || WhenSpan.spansDays(when: item.when, duration: item.duration),
                repeats: item.repeats.map { RepeatText.label($0, when: when) },
                open: open)
        }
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

    /// One answer: a small round button.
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

/// The item's date, read: a plain row, no fill behind it, holding the
/// calendar icon, the day or the days of the span over the
/// times ("All day" without one), the zone a time is fixed to and
/// "Event" on one. Nothing is changed here: a tap on the box opens the
/// date's page, a chevron at its end saying so.
struct ItemDateDisplay: View {
    /// The date on the clock it is shown on (`WhenZone.wall`).
    let when: String
    let duration: Int?
    let zone: String?
    let event: Bool
    /// How the event repeats, in words; nil when it does not.
    let repeats: String?
    let open: (() -> Void)?

    var body: some View {
        let lines = Self.lines(when: when, duration: duration, zone: zone, event: event, repeats: repeats)
        Button {
            open?()
        } label: {
            HStack(spacing: 12) {
                // `FieldRow`'s anatomy, but the icon level with the
                // middle of the two lines, not on the first's baseline.
                Image(systemName: "calendar")
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: lines.days)
                    Text(verbatim: lines.detail).font(.footnote).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .monospacedDigit()
                Spacer(minLength: 8)
                if open != nil {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        // No box until it is pressed, as the assignee's row.
        .buttonStyle(BareFieldStyle())
        .disabled(open == nil)
        .itemFieldOutset()
        .accessibilityElement(children: .combine)
    }

    /// What the box says. `days`: the day spelled out ("Friday 20
    /// Nov"), or for a span past it both ends, short ("Fri 20 Nov →
    /// Sun 22 Nov"). `detail`: the time, with the end's after it when
    /// there is a length ("14:00 – 15:00"), "All day" without one;
    /// then the zone, "Event" and how it repeats, each after a dot.
    static func lines(
        when: String, duration: Int?, zone: String?, event: Bool, repeats: String?
    ) -> (days: String, detail: String) {
        let startDay = String(when.prefix(10))
        let offset = WhenSpan.endOffset(when: when, duration: duration)
        var days = ItemView.dayText(startDay, calendar: WhenText.calendar)
        if offset > 0, let first = WhenText.date(startDay),
           let last = WhenText.calendar.date(byAdding: .day, value: offset, to: first)
        {
            days = "\(WhenText.dayLabel(startDay)) → \(WhenText.dayLabel(WhenText.day(last)))"
        }
        var parts: [String] = []
        if when.count >= 16, let start = WhenSpan.clock(of: when) {
            var time = String(when.dropFirst(11).prefix(5))
            if let duration, duration > 0 {
                let end = (start + duration) % WhenSpan.day
                time += " – " + String(format: "%02d:%02d", end / 60, end % 60)
            }
            parts.append(time)
            if let zone { parts.append(Zones.option(zone, day: when).label) }
        } else {
            parts.append(String(localized: "All day"))
        }
        if event { parts.append(String(localized: "Event")) }
        if let repeats { parts.append(repeats) }
        return (days, parts.joined(separator: " · "))
    }
}

/// How an event repeats, in words (spec/events-plan.md "Repeating
/// events"): the Mac's `RepeatField` and the web's. The weekly and
/// monthly rules name the day they fall on, read off the event's own
/// `when` on this device's clock.
enum RepeatText {
    /// The rules on offer, and the event's own when it is a custom one.
    static func rules(with rule: RepeatRule?) -> [RepeatRule?] {
        let basic: [RepeatRule?] = [nil, .daily, .weekdays, .weekly, .monthly]
        return basic.contains(rule) ? basic : basic + [rule]
    }

    static func label(_ rule: RepeatRule?, when: String, locale: Locale = .current) -> String {
        let day = Agenda.start(of: when) ?? Date()
        switch rule {
        case nil: return String(localized: "Does not repeat")
        case .daily: return String(localized: "Every day")
        case .weekdays: return String(localized: "Every weekday")
        case .weekly:
            let weekday = day.formatted(Date.FormatStyle(locale: locale).weekday(.wide))
            return String(localized: "Every week on \(weekday)")
        case .monthly:
            let date = ordinal(Calendar.current.component(.day, from: day), locale: locale)
            return String(localized: "Every month on the \(date)")
        // Made on the web, and not taken apart here.
        case .custom: return String(localized: "Custom repeat")
        }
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

/// The date's page, pushed over the item's: the date's boxes
/// (`ItemDateEditor`) under the bar, the item's title in it. It reads
/// the item itself, and rereads it on every doc change while shown.
struct ItemDatePage: View {
    @EnvironmentObject private var model: AppModel
    let ref: ItemRef
    /// Back to the item's page: the date was taken off, or the page
    /// was opened on no date and no day was picked.
    let close: () -> Void

    /// Tells Home a page over an item's is up, so its bottom bar
    /// (search, new item) stays away as it does on the item's page.
    @Environment(\.itemSubpage) private var itemSubpage

    private var item: ItemInfo? { model.itemDetails[ref.key] }

    var body: some View {
        Group {
            if let item {
                ItemDateEditor(ref: ref, item: item, abandon: close)
            } else {
                Color(.systemGroupedBackground).ignoresSafeArea()
            }
        }
        .onAppear { itemSubpage(true) }
        .onDisappear { itemSubpage(false) }
        .navigationTitle("Date")
        .navigationSubtitle(ItemTitle.shown(item?.text ?? ref.title))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: model.changeCount) { model.refreshItem(ref) }
    }
}

/// The date's boxes, on the date's page (`ItemDatePage`).
///
/// The boxes are the rows of the system's grouped form (grey page,
/// white sections), holding what the Mac panel's date and time rows
/// (`DateField.swift`) and the web's (`WhenField.tsx`) do: the start day
/// and, after an arrow, the day the span ends on (dim while that is
/// only the start day again: implied, not stored), and under them the
/// start time ("All day" while it has none) and, beside a time, the
/// end time. The form is whole from the start: with no date the end
/// day and the start time are there, muted, and take no tap until a
/// start day is picked.
///
/// A tap on a box makes it the selected one and brings up
/// its picker as a small sheet over the page, with no title: a
/// month calendar for a day (`DayPanel`), a time wheel for a time
/// (`TimePanel`). A day picked is written and the sheet closed in one
/// go; a time is written by its sheet's tick alone, and the
/// cross, or a drag down, leaves the item as it was. A wheel always
/// shows some time, so the tick on the start's, opened on an all-day
/// date and left alone, takes the time it opened on (09:00). A box
/// with something to take off ends in a cross (`ClearCross`), written
/// at once: the start time's makes the date all-day again, the
/// zone's makes the time floating. The whole date is taken off by
/// the "Clear date" button, a section of its own at the foot of the
/// form, which asks first. The days and the end time have no cross: an
/// end is changed in its picker. A binned item's boxes have none. Opened with no
/// date (the "Date" pill), the page opens on the start day's picker,
/// and is left again if that is left with no day picked, as it is when
/// the whole date is taken off.
///
/// Under the times, beside a time only, is the zone the time is fixed
/// to: its offset on the item's day and its city ("GMT+1 Paris"), a
/// muted "Time zone" while the time is floating. Its picker is a list
/// of zones narrowed by what is typed (`ZonePanel`); a tapped row is
/// written and the sheet closed. Picking one keeps
/// the digits in the boxes over it, which from then on read and write
/// that zone's clock; its box's cross makes the time floating again, at the
/// moment it had, so the boxes go back to the device's clock.
struct ItemDateEditor: View {
    @EnvironmentObject private var model: AppModel
    let ref: ItemRef
    let item: ItemInfo
    /// Left with no date, after the start day's picker or its cross:
    /// nothing to show, the page goes.
    let abandon: () -> Void
    /// On a capture's date page, while its item is not made yet
    /// (`ItemCaptureView`): makes the item, with what the capture
    /// holds, and hands it to a write. Nil on an item's page, where a
    /// write goes to `ref`.
    var ensure: ((@escaping (ItemRef) -> Void) -> Void)? = nil
    /// The same capture's held date taken off: there is no item to
    /// take it off, and none is made for that.
    var clearHeld: (() -> Void)? = nil
    /// The selected box, its picker up as a sheet.
    @State private var active: Box?
    /// A date was written from here: the item may not have caught up.
    @State private var wrote = false
    /// What the open sheet's picker stands on, waiting on the tick: a
    /// day (an offer is a whole date, maybe with a time), a time, a
    /// zone. Nil while nothing was picked in it.
    @State private var stagedDay: (when: String, offered: Bool)?
    @State private var stagedTime: Date?
    @State private var stagedZone: String?
    /// "Clear date" is waiting on its confirmation.
    @State private var askingClear = false

    enum Box: Identifiable {
        case start, end, startTime, endTime, zone
        var id: Self { self }
    }

    /// The date as the boxes show and edit it: on the clock of the
    /// zone the time is fixed to, the device's while it is floating.
    private var when: String? { item.when.map { WhenZone.wall($0, zone: item.whenZone) } }

    /// Write a date read on the boxes' clock, so in the item's zone
    /// when it has one (an all-day value drops the zone).
    private func write(_ value: String?, duration: DurationChange = .keep) {
        wrote = value != nil
        let when = value.map { WhenZone.fixed($0, zone: item.whenZone) }
        onItem { model, ref in model.setWhen(ref, when: when, duration: duration) }
    }

    /// A write on the item: `ref`, or the one a capture makes for it.
    private func onItem(_ body: @escaping (AppModel, ItemRef) -> Void) {
        let model = model
        if let ensure {
            ensure { body(model, $0) }
        } else {
            body(model, ref)
        }
    }

    var body: some View {
        editor
        // A binned item's date is shown, not changed.
        .allowsHitTesting(!binned)
        .sheet(item: $active, onDismiss: {
            unstage()
            if item.when == nil, !wrote { abandon() }
        }) { box in
            NavigationStack {
                // A box's picker starts from that box's value. A
                // day's and the zone's scroll themselves, under their
                // own bar.
                Group {
                    if box == .startTime || box == .endTime {
                        ScrollView { picker(box).padding() }
                            .scrollBounceBehavior(.basedOnSize)
                    } else {
                        picker(box)
                    }
                }
                // No title. A time's wheel has a cross and a tick; a
                // day's and the zone's sheets are searches, whose
                // bar is their own (`searchHeader`).
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if box == .startTime || box == .endTime {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel", systemImage: "xmark", role: .cancel, action: close)
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done", systemImage: "checkmark", role: .confirm) { confirm(box) }
                                .disabled(!changes(box))
                        }
                    }
                }
            }
            .presentationDetents(detents(of: box))
            .presentationDragIndicator(.visible)
        }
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

    /// The system's grouped form: the days in one section, the times
    /// and the zone in the next, then the event switch, and last, by
    /// itself, the button that takes the whole date off.
    private var editor: some View {
        Form {
            // The whole form from the start, date or no date: until
            // there is a start day the rows after it are there to be
            // seen, muted, and take no tap.
            Section {
                dateBox(.start)
                dateBox(.end).waitsForDate(item.when == nil)
            }
            Section {
                startTimeBox(when).waitsForDate(item.when == nil)
                if let when, item.isTimed {
                    endTimeBox(when)
                    // The zone a time is fixed to; an all-day date
                    // has none.
                    zoneBox(when)
                }
            }
            if let stored = item.when {
                // What the date means: something to do by then, or
                // something that happens then (spec/events-plan.md).
                // A span past one day is an event whatever the switch
                // says: on, and locked until it is one day again.
                let eventLocked = WhenSpan.spansDays(when: item.when, duration: item.duration)
                Section {
                    Toggle(isOn: Binding(
                        get: { item.event || eventLocked },
                        set: { event in onItem { $0.setEvent($1, event: event) } }
                    )) {
                        Text("Event")
                    }
                    .disabled(eventLocked)
                    // Only an event repeats: a task has one tick.
                    if item.event || eventLocked {
                        // The row says "Repeat" alone until it does.
                        Picker(selection: Binding(
                            get: { item.repeats },
                            set: { rule in
                                guard rule != item.repeats else { return }
                                onItem { $0.setRepeat($1, rule: rule) }
                            }
                        )) {
                            ForEach(RepeatText.rules(with: item.repeats), id: \.self) { rule in
                                Text(verbatim: RepeatText.label(rule, when: stored)).tag(rule)
                            }
                        } label: {
                            Text("Repeat")
                        } currentValueLabel: {
                            Text(verbatim: item.repeats.map { RepeatText.label($0, when: stored) } ?? "")
                        }
                        .pickerStyle(.menu)
                        .disabled(binned)
                    }
                }
                if !binned {
                    Section {
                        Button("Clear date", role: .destructive) { askingClear = true }
                            .frame(maxWidth: .infinity)
                            .confirmationDialog(
                                "Remove this date?", isPresented: $askingClear, titleVisibility: .visible
                            ) {
                                Button("Clear date", role: .destructive, action: clearDate)
                            }
                    }
                }
            }
        }
    }

    /// One row of the form: its glyph, what it says, and a cross when
    /// it has something to take off (`clear`). A tap anywhere else on
    /// it selects it.
    private func fieldBox<Content: View>(
        _ box: Box, _ systemImage: String, @ViewBuilder content: () -> Content
    ) -> some View {
        let clear = clear(of: box)
        return HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            content().lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            if let clear {
                // Its 44 pt target reaches past the row's line of
                // text without making the row taller.
                ClearCross(label: clear.label, confirm: clear.confirm, action: clear.action)
                    .frame(height: 22)
                    .padding(.trailing, -8)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { select(box) }
        .accessibilityAddTraits(active == box ? [.isButton, .isSelected] : .isButton)
    }

    /// A day's box, the start's or the end's.
    private func dateBox(_ box: Box) -> some View {
        let isEnd = box == .end
        let day = isEnd ? endDay : startDay
        let dim = day == nil || (isEnd && endOffset == 0)
        return fieldBox(box, isEnd ? "arrow.right" : "calendar") {
            Text(verbatim: day.map(WhenText.dayLabel) ?? (isEnd ? String(localized: "End date") : String(localized: "Date")))
                .foregroundStyle(dim ? .tertiary : .primary)
        }
    }

    private func startTimeBox(_ when: String?) -> some View {
        fieldBox(.startTime, "clock") {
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
        fieldBox(.zone, "globe") {
            if let zone = item.whenZone {
                Text(verbatim: Zones.option(zone, day: when).label)
            } else {
                Text("Time zone").foregroundStyle(.tertiary)
            }
        }
    }

    /// A tap on a box: it is the selected one, its picker up as a
    /// sheet.
    private func select(_ box: Box) {
        unstage()
        active = box
    }

    /// The cross: nothing picked in the sheet is kept.
    private func close() { active = nil }

    private func unstage() {
        stagedDay = nil
        stagedTime = nil
        stagedZone = nil
    }

    /// The tick has something to write: the picker stands on a value
    /// other than the box's, or on the one it opened on where the item
    /// has none yet (`confirm`).
    private func changes(_ box: Box) -> Bool {
        switch box {
        case .start:
            guard let when else { return true }
            guard let stagedDay else { return false }
            return stagedDay.offered ? stagedDay.when != when : stagedDay.when != startDay
        case .end:
            guard let stagedDay else { return false }
            return String(stagedDay.when.prefix(10)) != endDay
        case .startTime:
            guard let when, item.isTimed else { return true }
            guard let stagedTime else { return false }
            return WhenText.time(stagedTime) != String(when.dropFirst(11).prefix(5))
        case .endTime:
            guard (item.duration ?? 0) > 0 else { return true }
            guard let stagedTime else { return false }
            return WhenText.time(stagedTime) != WhenText.time(endTime)
        case .zone:
            guard let stagedZone else { return false }
            return stagedZone != item.whenZone
        }
    }

    /// The tick: what the sheet's picker stands on is written. A
    /// picker always shows some value, so with nothing picked the tick
    /// takes the one it opened on where the item has none yet (today
    /// with no date, 09:00 on an all-day date, an hour's length with
    /// no end).
    private func confirm(_ box: Box) {
        switch box {
        case .start:
            if let stagedDay {
                setStart(stagedDay.when, offered: stagedDay.offered)
            } else if item.when == nil {
                write(WhenText.today())
            }
        case .end:
            if let stagedDay { setEnd(String(stagedDay.when.prefix(10))) }
        case .startTime:
            if let stagedTime { setStartTime(stagedTime) } else if !item.isTimed { setStartTime(startTime) }
        case .endTime:
            if let stagedTime {
                setEndTime(stagedTime)
            } else if (item.duration ?? 0) <= 0 {
                setEndTime(endTime)
            }
        case .zone:
            if let stagedZone, stagedZone != item.whenZone { onItem { $0.setWhenZone($1, zone: stagedZone) } }
        }
        close()
    }

    /// A box's name, which its picker goes by for VoiceOver (no sheet
    /// has a title).
    private func title(of box: Box) -> String {
        switch box {
        case .start: String(localized: "Date")
        case .end: String(localized: "End date")
        case .startTime: String(localized: "Start")
        case .endTime: String(localized: "End")
        case .zone: String(localized: "Time zone")
        }
    }

    private var binned: Bool { item.binnedAt != nil }

    /// What a row's cross takes off, when there is something. The
    /// days and the end time have none: the whole date is taken off by
    /// the form's last button ("Clear date").
    private func clear(of box: Box) -> (label: String, confirm: String?, action: () -> Void)? {
        if binned { return nil }
        switch box {
        case .start, .end, .endTime:
            return nil
        case .startTime:
            return item.isTimed ? (String(localized: "Clear time"), nil, clearTime) : nil
        case .zone:
            return item.whenZone != nil ? (String(localized: "Remove time zone"), nil, removeZone) : nil
        }
    }

    /// How tall a box's sheet is: a month and the text box over it, a
    /// wheel, or half the screen of zones; a day's and the zones' can
    /// be pulled up for the keyboard.
    private func detents(of box: Box) -> Set<PresentationDetent> {
        switch box {
        case .start, .end: [.height(560), .large]
        case .startTime, .endTime: [.height(340)]
        case .zone: [.medium, .large]
        }
    }

    private func clearDate() {
        active = nil
        // The engine clears the duration with it.
        if let clearHeld { clearHeld() } else { write(nil) }
        // The page goes with the date.
        abandon()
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
        onItem { $0.setWhenZone($1, zone: nil) }
    }

    // MARK: Pickers

    /// A box's picker, started from the box's value. A day or a zone
    /// picked is written and the sheet closed; where a wheel rests is
    /// held for the tick (`confirm`).
    @ViewBuilder
    private func picker(_ box: Box) -> some View {
        switch box {
        case .start:
            DayPanel(
                title: title(of: box), initial: startDay ?? WhenText.today(), range: nil,
                offers: {
                    Self.offers(
                        typed: $0, current: when, today: WhenText.today(), tomorrow: WhenText.today(plus: 1))
                },
                cancel: close
            ) {
                stagedDay = ($0, $1)
                confirm(box)
            }
        case .end:
            DayPanel(
                title: title(of: box), initial: endDay ?? WhenText.today(), range: endRange,
                offers: { typed in
                    when.map { Self.endOffers(typed: typed, when: $0, duration: item.duration) } ?? []
                },
                cancel: close
            ) {
                stagedDay = ($0, $1)
                confirm(box)
            }
        case .startTime:
            TimePanel(title: title(of: box), initial: startTime) { stagedTime = $0 }
        case .endTime:
            TimePanel(title: title(of: box), initial: endTime) { stagedTime = $0 }
        case .zone:
            ZonePanel(zone: item.whenZone, day: when ?? WhenText.today(), cancel: close) {
                stagedZone = $0
                confirm(box)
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
        onItem { $0.setDuration($1, minutes: length > 0 ? length : nil) }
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
        let length = Self.length(from: when, toClock: end, was: item.duration)
        onItem { $0.setDuration($1, minutes: length) }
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

/// A day's picker, the sheet of a day's box: a text box in the bar
/// (no title; a cross beside it), the offers for what is typed in it,
/// and a month calendar. A pick is written at once and closes the
/// sheet, whether a day tapped on the calendar or an offer's row.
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
    /// The bar's cross.
    let cancel: () -> Void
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
        cancel: @escaping () -> Void,
        commit: @escaping (String, Bool) -> Void
    ) {
        self.title = title
        self.range = range
        self.offers = offers
        self.cancel = cancel
        self.commit = commit
        _day = State(initialValue: WhenText.date(initial) ?? Date())
    }

    private var typed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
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
            .padding()
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        // On the scroll view, not in it: the bar spans the sheet and
        // stays put.
        .searchHeader(cancel: cancel) { typedBox }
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

/// A time's picker, the sheet of a time's box: the system's
/// wheel, the time it rests on told to the sheet, whose tick writes it.
private struct TimePanel: View {
    let title: String
    let pick: (Date) -> Void
    @State private var time: Date

    init(title: String, initial: Date, pick: @escaping (Date) -> Void) {
        self.title = title
        self.pick = pick
        _time = State(initialValue: initial)
    }

    var body: some View {
        DatePicker(
            title,
            selection: Binding(
                get: { time },
                set: {
                    time = $0
                    pick($0)
                }),
            displayedComponents: .hourAndMinute
        )
        .datePickerStyle(.wheel)
        .labelsHidden()
        .frame(maxWidth: .infinity)
    }
}

/// The zone's picker, the sheet of the zone's box: a text box
/// and the zones it names (`Zones` in the Kit: city, id, name or
/// offset, by word prefix), every zone by city with the device's own
/// first while nothing is typed. Each row is the city over the zone's
/// name, its offset on the item's day at the trailing edge, the
/// stored zone's ticked. A tap on a row is the pick, written at once.
/// The text box is in the bar, a cross beside it.
private struct ZonePanel: View {
    /// The stored zone.
    let zone: String?
    /// The item's day, or its whole `when`: offsets are quoted as of
    /// it.
    let day: String
    /// The bar's cross.
    let cancel: () -> Void
    let commit: (String) -> Void

    @State private var query = ""
    @FocusState private var typing: Bool

    var body: some View {
        let zones = Zones.suggestions(query, in: Zones.options(day: day), first: Zones.deviceZone())
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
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
            .padding()
        }
        .scrollDismissesKeyboard(.interactively)
        .searchHeader(cancel: cancel) { typedBox }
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
