// The item panel: the selected row's item, at the right of the window.
// The iOS item page (apple/MonoplanIOS/Monoplan/ItemView.swift) laid
// out the same way, top to bottom: status, title, list, planned date,
// place, notes (`NotesField.swift`), then the activity log. Read from
// `Engine.item` in the window's snapshot, so it is reread on every doc
// change like the rest.
//
// The checkbox ticks and reopens the item, the star stars and unstars
// it: a row of buttons, the page's first (`ItemActionBar` in
// `MainSplit.swift`). Duplicate and Move to Bin are in the Edit menu
// (`MainMenu.swift`).
// The list row moves the item (`ListField.swift`); the planned date
// (`DateField.swift`), its times (`TimeField.swift`) and the place
// (`PlaceField.swift`) are edited in place, as are the files and the
// notes.

import MapKit
import MonoplanCore
import MonoplanMacKit
import MonoplanNotes
import SwiftUI

struct ItemPanel: View {
    /// Nil until the read for a new selection lands.
    let item: ItemInfo?
    /// What tells this page's views from another's (their state is
    /// kept while it holds): the item's id, or a capture's own, which
    /// the item it becomes keeps.
    let identity: String
    /// A capture (`ItemCapture`): the item is not made yet. Its title
    /// and list are what it will be made with; a date, a place or
    /// notes set here make it. It has no history to show.
    var isNew = false
    /// The title takes the caret as the page appears: a new item
    /// begun from the toolbar, with nothing typed yet.
    var focusTitle = false
    /// The title is asked to take the caret now (a double-click on the
    /// item's row, or Return on the rows: `MainWindowModel.editTitle`);
    /// `titleEditTaken` once it has.
    var editTitle = false
    var titleEditTaken: () -> Void = {}
    /// Return in the title: the keyboard goes back to the rows. Nil on
    /// a capture, whose title being typed makes the item.
    var titleReturned: (() -> Void)?
    /// The item's controls (`ItemActionBar`), the page's first row,
    /// scrolling with it; none on a capture.
    var actions: AnyView?
    /// The item's workspace when it is a shared one.
    let workspaceName: String?
    /// The lists the item can be moved to: its workspace's, Inbox
    /// first.
    let lists: [PanelList]
    /// Every other open workspace with its lists, offered after the
    /// item's own: a pick there moves the item across workspaces.
    let otherLists: [PanelListGroup]
    /// The title was edited: the new one, trimmed, not empty and not
    /// the old one.
    let retitle: (ItemInfo, String) -> Void
    /// Another list was picked for the item: its id.
    let move: (ItemInfo, String) -> Void
    /// A list of another workspace was picked: the workspace (as a
    /// typed call takes it, nil being Home) and the list's id.
    let moveAcross: (ItemInfo, String?, String) -> Void
    /// The account's known places matching the text.
    let knownPlaces: (String, @escaping ([PlaceSuggestion]) -> Void) -> Void
    /// A place was picked for the item, or cleared (nil); `exact` for
    /// a known place, written as it is.
    let setPlace: (ItemInfo, Place?, Bool) -> Void
    /// A date was picked for the item, or cleared (nil), with what
    /// becomes of its duration.
    let setWhen: (ItemInfo, String?, DurationChange) -> Void
    /// The item's timed date was fixed to an IANA zone, or made
    /// floating again (nil).
    let setWhenZone: (ItemInfo, String?) -> Void
    /// The item was marked an event, or a task again.
    let setEvent: (ItemInfo, Bool) -> Void
    /// How the event repeats was picked; nil stops it.
    let setRepeat: (ItemInfo, RepeatRule?) -> Void
    /// The alert near the item's place was turned on or off
    /// (spec/place-alerts.md); nil while it is a capture, which has no
    /// switch.
    let setPlaceAlert: ((ItemInfo, Bool) -> Void)?
    /// Who the item can be assigned to; nil on Home, which has no
    /// assignee row.
    let assignment: PanelAssignment?
    /// The item was assigned to a member (their account id), or
    /// unassigned (nil).
    let setAssignee: (ItemInfo, String?) -> Void
    /// The item's length was set, in minutes, or taken off (nil).
    let setDuration: (ItemInfo, Int?) -> Void
    /// The item's attachments (spec/attachments.md), added and shown in
    /// the notes (`NotesFiles.swift`): whether there is an account to
    /// hold a file, one uploaded, an upload that failed once its item
    /// was no longer shown, one looked up by id, one fetched into
    /// Downloads.
    let canAttach: Bool
    let attachFile: (ItemInfo, URL, NotesImageSize?, @escaping (Result<NotesFileRef, Error>) -> Void) -> Void
    let attachFailed: (Error) -> Void
    let findFile: (String, @escaping (Result<ItemFile?, Error>) -> Void) -> Void
    let openFile: (ItemFile, @escaping (Result<URL, Error>) -> Void) -> Void
    /// One deleted for good from its menu in the notes, once confirmed.
    let removeFile: (ItemFile) -> Void
    /// The bytes of a picture the notes draw; nil for a file that is
    /// not one.
    let fetchImage: (ItemFile, @escaping (Result<Data?, Error>) -> Void) -> Void
    /// One write of the item's notes (`NotesField.swift`): before
    /// returning when the flag is set (the app is quitting), and the
    /// completion gets the notes as it left them, nil if it failed.
    let editNotes: (ItemInfo, NotesWrite, Bool, @escaping (String?) -> Void) -> Void

    /// Over the page's first row: its 20 pt status row is centred
    /// 24 pt under the bar, on the line of the first nav row and the
    /// first list row (`ItemList.topPad`).
    static let topPad: CGFloat = 14

    var body: some View {
        Group {
            if let item {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let actions { actions }
                        // The bin masks an item: nothing of it is
                        // edited until it is restored.
                        if item.item.binnedAt == nil {
                            PanelTitle(
                                text: item.item.text, autofocus: focusTitle, edit: editTitle,
                                editTaken: titleEditTaken, returned: titleReturned
                            ) {
                                retitle(item, $0)
                            }
                                .id(identity)
                        } else {
                            ItemTitleText(item.item.text)
                                .font(.title2.weight(.medium))
                                .foregroundStyle(.textSecondary)
                                .textSelection(.enabled)
                                // Nothing to edit: the ask is dropped,
                                // not kept for a restore.
                                .onAppear { if editTitle { titleEditTaken() } }
                                .onChange(of: editTitle) { if editTitle { titleEditTaken() } }
                        }
                        fields(item)
                            // The list, date and time lists float over the rows below.
                            .zIndex(1)
                        PanelRule()
                        // In one place for a capture and the item it
                        // becomes, so the caret stays in it.
                        notes(item)
                        // Nothing has happened to a capture yet.
                        if !isNew {
                            PanelRule()
                            activity(item)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .bottom], 16)
                    .padding(.top, Self.topPad)
                }
            } else {
                Color.clear
            }
        }
        .frame(maxHeight: .infinity)
    }

    /// List, a rule, the assignee on a shared workspace, a rule,
    /// planned date, its time under it when timed, a rule, then the
    /// place. The date and
    /// place rows are always there, muted when empty. Each row is a
    /// box (`panelBox`): the list's is always filled, the others' only
    /// under the pointer.
    private func fields(_ item: ItemInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ListField(
                current: ListFieldValue(item), workspaceName: workspaceName,
                lists: listOptions(item), others: otherOptions(item),
                pick: { move(item, $0) }, pickAcross: { moveAcross(item, $0, $1) }
            )
            .id(identity)
            // Its list floats over every row under it, the date and
            // place fields' included.
            .zIndex(3)
            if let assignment {
                // Whose it is, ruled off from where it sits.
                PanelRule().padding(.vertical, 4)
                AssigneeField(
                    assignee: item.item.assignee, assignment: assignment,
                    locked: item.item.binnedAt != nil
                ) { setAssignee(item, $0) }
            }
            // The list, the date rows and the place are set apart: a
            // rule between each, with 16 pt between it and a row's
            // text (the stack's 4, 4 more, and the 8 inside a box).
            PanelRule().padding(.vertical, 4)
            // A time fixed to a zone reads on that zone's clock in
            // the date and time rows, the one place it does
            // (spec/calendar-plan.md "Fixed instants"); what is
            // edited there is written back in the zone.
            let zone = item.item.whenZone
            let shownWhen = item.item.when.map { WhenZone.wall($0, zone: zone) }
            if item.item.binnedAt == nil {
                DateField(when: shownWhen, duration: item.item.duration.map(Int.init)) {
                    setShownWhen(item, $0, $1)
                }
                .id(identity)
                // Its offers and month float over the rows under it.
                .zIndex(2)
            } else if let when = shownWhen {
                PanelField(
                    text: Self.dayText(String(when.prefix(10))),
                    note: Self.timeText(when) == nil ? Self.lengthText(item) : nil
                ) {
                    PanelGlyph(image: NavArt.calendar)
                }
            } else {
                PanelField(text: String(localized: "Date"), empty: true) { PanelGlyph(image: NavArt.calendar) }
            }
            // The times, on a row of their own under the day, in two
            // columns: when it starts ("All day" while it has no
            // time), then, once it has a start, when it ends (a muted
            // "End" while it has no length).
            if let when = shownWhen, item.item.binnedAt == nil {
                let start = TimeOffers.minutes(of: when)
                // Each box is outset by its inset, so 4 pt shows
                // between the two.
                HStack(spacing: PanelBox.inset * 2 + 4) {
                    TimeField(
                        value: start, placeholder: String(localized: "All day"),
                        label: String(localized: "Start time"), systemImage: "clock",
                        clearLabel: String(localized: "Clear time")
                    ) {
                        setTime(item, $0)
                    }
                    if let start {
                        let length = max(0, item.item.duration.map(Int.init) ?? 0)
                        // A retyped end stays on the day it lands on.
                        let offset = (start + length) / TimeOffers.day
                        TimeField(
                            value: length > 0 ? (start + length) % TimeOffers.day : nil,
                            placeholder: String(localized: "End"),
                            label: String(localized: "End time"), systemImage: "arrow.right",
                            after: start,
                            hint: {
                                TodayMenu.span(
                                    TimeInterval(TimeOffers.duration(from: start, to: $0, dayOffset: offset) * 60))
                            }
                        ) {
                            guard let end = $0 else { return }
                            setDuration(item, TimeOffers.duration(from: start, to: end, dayOffset: offset))
                        }
                    }
                }
                .id(identity)
                // Their lists float over the rows under them.
                .zIndex(1.5)
            } else if let when = shownWhen, let time = Self.timeText(when) {
                HStack(spacing: PanelBox.inset * 2 + 4) {
                    PanelField(text: time) { Image(systemName: "clock") }
                    let end = Self.endTimeText(when, duration: item.item.duration.map(Int.init))
                    PanelField(text: end ?? String(localized: "End"), empty: end == nil) {
                        Image(systemName: "arrow.right")
                    }
                }
            }
            // The zone the time is fixed to, under the times and only
            // beside one: blank is floating.
            if let when = shownWhen, when.count >= 16 {
                if item.item.binnedAt == nil {
                    ZoneField(zone: zone, day: when) { setWhenZone(item, $0) }
                        .id(identity)
                        // Its list floats over the rows under it.
                        .zIndex(1.25)
                } else if let zone {
                    PanelField(text: Zones.option(zone, day: when).label) { Image(systemName: "globe") }
                }
            }
            // What the date means: something to do by then, or
            // something that happens then (spec/events-plan.md).
            if let when = item.item.when, item.item.binnedAt == nil {
                let spans = WhenSpan.spansDays(when: when, duration: item.item.duration.map(Int.init))
                EventToggle(event: item.item.event, locked: spans) { setEvent(item, $0) }
                // Only an event repeats: a task has one tick. Its days
                // are this device's, whatever zone its time is fixed to.
                if item.item.event || spans, !isNew {
                    RepeatField(rule: item.item.repeats, when: when) { setRepeat(item, $0) }
                }
            }
            PanelRule().padding(.vertical, 4)
            // The place row with no map or address under it ends the
            // block. Its box has 8 pt of nothing under its text, which
            // would put the text 24 pt over the rule after the block
            // against the 16 under the rule before it: the row gives
            // those 8 back.
            let bare = item.item.place?.lat == nil && (item.item.place?.address ?? "").isEmpty
            let trim: CGFloat = bare ? -PanelBox.inset : 0
            if item.item.binnedAt == nil {
                PlaceField(place: item.item.place, knownPlaces: knownPlaces, trim: trim) {
                    setPlace(item, $0, $1)
                }
                .id(identity)
            } else if let place = item.item.place {
                PanelField(text: place.label) { PanelGlyph(image: NavArt.pin) }
                    .padding(.bottom, trim)
            } else {
                PanelField(text: String(localized: "Location"), empty: true) { PanelGlyph(image: NavArt.pin) }
                    .padding(.bottom, trim)
            }
            if let place = item.item.place, let lat = place.lat, let lon = place.lon {
                PlaceMapCard(label: place.label, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon))
                    .padding(.top, 4)
            }
            // The address whole, under the map (under the place's row
            // when it has no map): every line of it, never cut short.
            // A copy button to its right puts the name and address on
            // the pasteboard as one line.
            if let place = item.item.place, let address = place.address, !address.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(verbatim: address)
                        .font(.footnote)
                        .foregroundStyle(.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    PlaceCopyButton(text: PlaceCopyButton.line(label: place.label, address: address))
                }
                .padding(.top, 4)
            }
            // Whether to be alerted near the place: this account's
            // choice for a task (not an event) with a place on the
            // map. Only an iPhone shows the alert (spec/place-alerts.md).
            if let setPlaceAlert, !item.item.event, item.item.binnedAt == nil,
                item.item.place?.lat != nil, item.item.place?.lon != nil
            {
                PlaceAlertToggle(on: item.placeAlert) { setPlaceAlert(item, $0) }
                    .padding(.top, 4)
            }
        }
    }

    /// A start time picked for the item's day, or taken off (nil: the
    /// date is all-day again; the length is kept, so a time put back
    /// brings the end back with it). A time put on an all-day span of
    /// whole days would end a day late (Tue to Thu as three days is 72
    /// hours, so from Tue 09:00 it would end Fri 09:00): that length is
    /// reshaped to end on the same last day, an hour after the start.
    private func setTime(_ item: ItemInfo, _ minutes: Int?) {
        guard let when = item.item.when.map({ WhenZone.wall($0, zone: item.item.whenZone) }) else { return }
        let day = String(when.prefix(10))
        guard let minutes else { return setShownWhen(item, day, .keep) }
        var change = DurationChange.keep
        if when.count < 16, let length = item.item.duration.map(Int.init),
           length >= 2 * TimeOffers.day, length % TimeOffers.day == 0 {
            change = .minutes(minutes: UInt32(length - TimeOffers.day + 60))
        }
        setShownWhen(item, "\(day)T\(TimeOffers.text(minutes))", change)
    }

    /// Write a date as the date and time rows show it: on the clock
    /// of the zone the item is fixed to, when it is to one.
    private func setShownWhen(_ item: ItemInfo, _ when: String?, _ change: DurationChange) {
        setWhen(item, when.map { WhenZone.fixed($0, zone: item.item.whenZone) }, change)
    }

    /// The notes, edited in place. A binned item's are shown, not
    /// edited, as the rest of it.
    private func notes(_ item: ItemInfo) -> some View {
        NotesField(
            notes: item.notes, locked: item.item.binnedAt != nil,
            files: NotesFiles(
                own: item.files, canAttach: canAttach, find: findFile,
                attach: { attachFile(item, $0, $1, $2) }, attachFailed: attachFailed,
                open: { file, done in
                    openFile(file) { result in
                        if case .success(let url) = result { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        done(result.map { _ in nil })
                    }
                },
                image: fetchImage,
                remove: removeFile,
                says: engineErrorMessage)
        ) { editNotes(item, $0, $1, $2) }
            .id(identity)
    }

    /// The list picker's rows: the workspace's lists, plus the item's own
    /// when it is not among them (archived, or the calendar's), so
    /// there is always a row to tick.
    private func listOptions(_ item: ItemInfo) -> [PanelList] {
        // For an item with a date, "no list" is the Calendar, not Inbox.
        let lists = lists.map { Self.noList($0, dated: item.item.when != nil) }
        if lists.contains(where: { $0.id == item.item.listId }) { return lists }
        return lists + [PanelList(id: item.item.listId, name: item.listLabel, icon: item.listIcon)]
    }

    /// The other workspaces' rows, "no list" named the same way.
    private func otherOptions(_ item: ItemInfo) -> [PanelListGroup] {
        otherLists.map { group in
            PanelListGroup(
                workspace: group.workspace, name: group.name, shared: group.shared,
                lists: group.lists.map { Self.noList($0, dated: item.item.when != nil) })
        }
    }

    private static func noList(_ list: PanelList, dated: Bool) -> PanelList {
        dated && list.id == MainWindowModel.inbox
            ? PanelList(id: list.id, name: MainWindowModel.noListLabel(dated: true), icon: nil)
            : list
    }

    /// The item's timeline as label and value rows, the label at the
    /// leading edge and the value at the trailing: who created it (on
    /// a shared workspace), when, and once closed, when and how long
    /// it took.
    private func activity(_ item: ItemInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            // Who added it, on a shared workspace (`assignment` is nil
            // on Home): their email beside their avatar, the avatar
            // alone while the members are not known.
            if let assignment, let creator = item.item.createdBy {
                let member = assignment.members?.first(where: { $0.accountId == creator })
                activityRow(String(localized: "Created by")) {
                    if assignment.members != nil {
                        Text(verbatim: member?.email ?? String(localized: "A former member"))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    MemberAvatar(accountId: creator, email: member?.email, side: 16)
                }
            }
            activityRow(String(localized: "Created"), Self.stamp(item.item.createdAt))
            if let closedAt = item.closedAt {
                activityRow(
                    item.item.state == .done ? String(localized: "Completed") : String(localized: "Cancelled"),
                    Self.stamp(closedAt))
                if let took = Self.elapsed(from: item.item.createdAt, to: closedAt) {
                    activityRow(String(localized: "Elapsed"), took)
                }
            }
            // In the Bin: when it went there, the last row.
            if let binnedAt = item.item.binnedAt {
                activityRow(String(localized: "Binned"), Self.stamp(binnedAt))
            }
        }
        .foregroundStyle(.textSecondary)
    }

    private func activityRow(_ label: String, _ value: String) -> some View {
        activityRow(label) {
            Text(verbatim: value)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .textSelection(.enabled)
        }
    }

    private func activityRow(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        // The least gap between the two is 4 pt, so that a date with its
        // year stays on one line in the narrowest panel, beside a
        // scroll bar too. No `Spacer`: the stack's spacing would be
        // counted on both sides of it.
        HStack(alignment: .center, spacing: 4) {
            Text(verbatim: label).fixedSize()
            HStack(spacing: 8) { value() }
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Formatting

    /// The workflow state's name.
    static func statusLabel(_ item: ItemInfo) -> String {
        statusLabel(item.item.state)
    }

    static func statusLabel(_ state: ItemState) -> String {
        switch state {
        case .backlog: return String(localized: "Backlog")
        case .todo: return String(localized: "To do")
        case .inProgress: return String(localized: "In progress")
        case .review: return String(localized: "Review")
        case .done: return String(localized: "Done")
        case .cancelled: return String(localized: "Cancelled")
        }
    }

    /// The states a status menu offers, as on iOS: all six, in ladder
    /// order.
    static let taskStates: [ItemState] = [.backlog, .todo, .inProgress, .review, .done, .cancelled]

    /// A list's glyph: the sidebar's for the Inbox (the Calendar's
    /// when the item has a date and so lives there), a user list's icon
    /// (`icon`, the stored value) in its colour for any other.
    @ViewBuilder
    static func listIcon(_ listId: String, icon: String?, dated: Bool) -> some View {
        switch listId {
        case MainWindowModel.inbox: PanelGlyph(image: dated ? NavArt.calendar : NavArt.inbox)
        default:
            let parsed = ListIcon(stored: icon)
            PanelGlyph(image: parsed.image, tint: parsed.color?.swiftUIColor)
        }
    }

    /// A planned date's clock time, "14:00"; nil when it has none.
    static func timeText(_ when: String) -> String? {
        when.count >= 16 ? String(when.dropFirst(11).prefix(5)) : nil
    }

    /// When a timed date ends, "15:30": its start and its length, on
    /// the clock alone (an end past midnight is the next day's time).
    /// Nil without a time or a length.
    static func endTimeText(_ when: String, duration: Int?) -> String? {
        guard let start = timeText(when),
              let minutes = duration, minutes > 0,
              let hour = Int(start.prefix(2)), let minute = Int(start.suffix(2))
        else { return nil }
        let end = (hour * 60 + minute + minutes) % 1440
        return String(format: "%02d:%02d", end / 60, end % 60)
    }

    /// A `YYYY-MM-DD` spelled out in the local calendar; the raw text if
    /// it does not parse.
    static func dayText(_ day: String, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let date = Agenda.start(of: day, calendar: calendar) else { return day }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
        }
        return date.formatted(.dateTime.weekday(.wide).day().month(.abbreviated).year())
    }

    /// How long it runs: the duration beside a timed date ("1h 30m"),
    /// whole days beside an all-day one once it spans more than one
    /// (spec/calendar-plan.md).
    static func lengthText(_ item: ItemInfo) -> String? {
        guard let minutes = item.item.duration.map(Int.init), minutes > 0 else { return nil }
        if (item.item.when?.count ?? 0) >= 16 { return TodayMenu.span(TimeInterval(minutes * 60)) }
        let days = (minutes + 1439) / 1440
        return days >= 2 ? String(localized: "\(days) days") : nil
    }

    /// An instant for the activity log: "Today 2:05 PM" today, otherwise
    /// the locale's day and abbreviated month, "9 Nov 2:05 PM", the year
    /// only when it is not this one. The rows show it in monospaced
    /// digits, end-aligned, so they compare at a glance one under the
    /// other.
    static func stamp(_ millis: Int64, now: Date = Date(), calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: Double(millis) / 1000)
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) {
            return String(localized: "Today \(time)")
        }
        let day = calendar.isDate(date, equalTo: now, toGranularity: .year)
            ? date.formatted(.dateTime.day().month(.abbreviated))
            : date.formatted(.dateTime.day().month(.abbreviated).year())
        return day + " " + time
    }

    /// "1d 3h": two units at most, the larger first, the smaller only
    /// when it is not zero, each a single letter (y, d, h, m, s; no
    /// weeks or months, whose letters would be taken for something
    /// else). The same in every language.
    static func elapsed(from start: Int64, to end: Int64) -> String? {
        let seconds = max(0, end - start) / 1000
        let units: [(Int64, String)] = [(365 * 86400, "y"), (86400, "d"), (3600, "h"), (60, "m"), (1, "s")]
        guard let first = units.firstIndex(where: { seconds >= $0.0 }) else { return "0s" }
        let whole = seconds / units[first].0
        var text = "\(whole)\(units[first].1)"
        if first + 1 < units.count {
            let rest = (seconds - whole * units[first].0) / units[first + 1].0
            if rest > 0 { text += " \(rest)\(units[first + 1].1)" }
        }
        return text
    }
}

extension ItemState {
    /// Done or Cancelled: nothing left to do.
    var isClosed: Bool { self == .done || self == .cancelled }
}

extension ItemInfo {
    /// The list's display name: the doc's, else the reserved label.
    var listLabel: String {
        if let listName { return listName }
        switch item.listId {
        case MainWindowModel.inbox: return MainWindowModel.noListLabel(dated: item.when != nil)
        default: return item.listId
        }
    }

    /// When the item was closed, while it is: the completion stamp for
    /// Done (falling back to the register's transition), the register's
    /// own instant for Cancelled, which stamps nothing.
    var closedAt: Int64? {
        switch item.state {
        case .done: return item.doneAt ?? item.lifecycleAt
        case .cancelled: return item.lifecycleAt
        default: return nil
        }
    }
}

/// A list the panel's item can be moved to.
struct PanelList: Identifiable {
    let id: String
    let name: String
    let icon: String?
    /// 1 for a nested list, shown under its parent (the pickers list
    /// in tree order, `NavSection.pickerLists`); 0 otherwise.
    var depth = 0
}

/// Another workspace's lists, for the list picker: what a typed call's
/// `workspace` takes (nil is Home), its name, and whether it is a
/// shared one (its rows name it only then).
struct PanelListGroup {
    let workspace: String?
    let name: String
    let shared: Bool
    let lists: [PanelList]
}

/// One of `NavArt`'s glyphs as a panel row's icon, where a symbol
/// would be: an image's baseline is its bottom edge, so it is lowered
/// to sit on the text's baseline the way a symbol does.
struct PanelGlyph: View {
    let image: NSImage
    var size: CGFloat = 15
    /// A list's colour, over the surrounding ink.
    var tint: Color? = nil

    var body: some View {
        NavIcon(image: image, size: size, tint: tint)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - size * 0.2 }
    }
}

/// What the assignee row needs of the item's workspace: its members
/// when the list is known (nil while it is loading or the server
/// cannot be reached).
struct PanelAssignment {
    let members: [WorkspaceMember]?
}

/// Who the item is assigned to, on a shared workspace
/// (spec/sharing-plan.md "Assignment"): the assignee's email, or a muted
/// "Assign", and a click offers the workspace's members and
/// "Unassigned". One assignee, so a pick replaces the last. An assignee
/// the member list does not hold is a former member; while the list is
/// not known the row says only that there is one. Display first, as the
/// other rows: the box fills under the pointer only.
private struct AssigneeField: View {
    let assignee: String?
    let assignment: PanelAssignment
    /// A binned item: shown, not offered.
    let locked: Bool
    let set: (String?) -> Void

    private var name: String? {
        guard let assignee else { return nil }
        if let member = assignment.members?.first(where: { $0.accountId == assignee }) { return member.email }
        return assignment.members == nil ? String(localized: "Assigned") : String(localized: "A former member")
    }

    var body: some View {
        let row = PanelField(text: name ?? String(localized: "Assign"), empty: assignee == nil, selectable: locked) {
            // The assignee's avatar in the icon's place once there is
            // one (a former member's is the dashed "?"), as on iOS.
            if let assignee {
                MemberAvatar(
                    accountId: assignee,
                    email: assignment.members?.first(where: { $0.accountId == assignee })?.email,
                    side: 16)
            } else {
                Image(systemName: "person")
            }
        }
        if locked {
            row
        } else {
            Menu {
                Picker("Assignee", selection: Binding(get: { assignee ?? "" }, set: { set($0.isEmpty ? nil : $0) })) {
                    Text("Unassigned").tag("")
                    ForEach(assignment.members ?? [], id: \.accountId) { member in
                        Text(verbatim: member.email).tag(member.accountId)
                    }
                    if let assignee, let name, assignment.members?.contains(where: { $0.accountId == assignee }) != true {
                        Text(verbatim: name).tag(assignee)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                row
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
        }
    }
}

/// One field of the panel, in the panel's box (`panelBox`): its icon,
/// its value, and a muted note at the trailing edge when there is one.
/// `empty` mutes a field that is unset. `selectable` is off in a menu's
/// label: selectable text takes the clicks on it, and the menu would
/// open only from beside the words.
private struct PanelField<Icon: View>: View {
    let text: String
    var note: String? = nil
    var empty = false
    var selectable = true
    @ViewBuilder let icon: Icon

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            icon
                .foregroundStyle(empty ? .textMuted : .textSecondary)
                .frame(width: 20)
            let words = Text(verbatim: text)
                .lineLimit(1)
                .foregroundStyle(empty ? .textMuted : .textPrimary)
            if selectable { words.textSelection(.enabled) } else { words }
            if let note {
                Spacer(minLength: 8)
                Text(verbatim: note).font(.footnote).foregroundStyle(.textSecondary).lineLimit(1)
            }
        }
        .panelBox(filled: false)
    }
}

/// The event flag of a dated item, as a small switch at the row's
/// leading edge with its name after it, as on the web. The whole row
/// takes the click. `locked` is a span past one day holding it on: such
/// an item is an event whatever the switch says, so it cannot be turned
/// off until the span is one day again.
private struct EventToggle: View {
    let event: Bool
    var locked = false
    let set: (Bool) -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Toggle("Event", isOn: Binding(get: { event || locked }, set: set))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(locked)
            Text("Event")
                .lineLimit(1)
                .foregroundStyle(event || locked ? .textPrimary : .textSecondary)
        }
        .panelBox(filled: false)
        .onTapGesture { if !locked { set(!event) } }
        .accessibilityElement(children: .combine)
    }
}

/// How an event repeats (spec/events-plan.md "Repeating events"), under
/// its switch: a click offers the basic rules, the web's `RepeatField`.
/// The weekly and monthly ones name the day they fall on, read off the
/// event's own date. A muted "Repeat" while it does not, as the other
/// rows with nothing set.
struct RepeatField: View {
    let rule: RepeatRule?
    /// The event's `when` on this device's clock.
    let when: String
    let set: (RepeatRule?) -> Void

    /// The rules on offer, and the event's own when it is a custom one.
    private var rules: [RepeatRule?] {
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

    var body: some View {
        Menu {
            Picker("Repeat", selection: Binding(get: { rule }, set: { if $0 != rule { set($0) } })) {
                ForEach(rules, id: \.self) { rule in
                    Text(verbatim: Self.label(rule, when: when)).tag(rule)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            PanelField(
                text: rule == nil ? String(localized: "Repeat") : Self.label(rule, when: when),
                empty: rule == nil, selectable: false
            ) {
                Image(systemName: "repeat")
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Repeat")
        .accessibilityValue(Text(verbatim: Self.label(rule, when: when)))
    }
}

/// Whether the account is alerted near a task's place, as
/// `EventToggle`: a small switch with its name after it, the name saying
/// the alert shows on iOS, not here.
private struct PlaceAlertToggle: View {
    let on: Bool
    let set: (Bool) -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Toggle("Notify when nearby (iOS)", isOn: Binding(get: { on }, set: set))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
            Text("Notify when nearby (iOS)")
                .lineLimit(1)
                .foregroundStyle(on ? .textPrimary : .textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .padding(.vertical, 4)
        .onTapGesture { set(!on) }
        .accessibilityElement(children: .combine)
    }
}

/// The box every field of the panel sits in: full width, its icon and
/// text inset, outset by that inset so they stay in line with the
/// title over them and the notes under. Its faint fill shows always
/// when `filled` (the list's, a search box), else only under the
/// pointer.
enum PanelBox {
    static let inset: CGFloat = 8
    static let height: CGFloat = 32
    static let radius: CGFloat = 8
}

private struct PanelBoxModifier: ViewModifier {
    let filled: Bool
    @State private var hovered = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: PanelBox.radius, style: .continuous)
        content
            .padding(.horizontal, PanelBox.inset)
            .frame(maxWidth: .infinity, minHeight: PanelBox.height, alignment: .leading)
            .background(Color.paneShade.opacity(filled || hovered ? 1 : 0), in: shape)
            .contentShape(shape)
            .onHover { hovered = $0 }
            .padding(.horizontal, -PanelBox.inset)
    }
}

extension View {
    func panelBox(filled: Bool = true) -> some View {
        modifier(PanelBoxModifier(filled: filled))
    }
}

/// A place with coordinates as a small map: a pin at the spot, a few
/// streets around it. A picture, not a control; a click opens the spot
/// in Apple Maps under the place's own label. Map tiles come from
/// Apple, so showing the card tells Apple roughly where the place is.
private struct PlaceMapCard: View {
    @Environment(\.openURL) private var openURL
    let label: String
    let coordinate: CLLocationCoordinate2D

    var body: some View {
        Map(
            initialPosition: .region(MKCoordinateRegion(
                center: coordinate, latitudinalMeters: 600, longitudinalMeters: 600)),
            interactionModes: []
        ) {
            Marker(label, coordinate: coordinate)
        }
        // A new place is a new map: `initialPosition` is read once.
        .id("\(coordinate.latitude),\(coordinate.longitude)")
        .allowsHitTesting(false)
        .frame(height: 140)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { if let url = mapsURL { openURL(url) } }
        .accessibilityElement()
        .accessibilityLabel(Text("Map of \(label)"))
        .accessibilityAddTraits(.isButton)
    }

    /// Apple Maps at the coordinates, the pin named by our label.
    private var mapsURL: URL? {
        var parts = URLComponents(string: "https://maps.apple.com/")
        parts?.queryItems = [
            URLQueryItem(name: "ll", value: "\(coordinate.latitude),\(coordinate.longitude)"),
            URLQueryItem(name: "q", value: label),
        ]
        return parts?.url
    }
}

/// The item's title, edited in place: it reads as the heading it was
/// and takes the caret on a click. Return or the focus leaving commits;
/// an empty title is not one, and puts the old one back. Escape is
/// the panel's (it shuts), and the edit so far is committed as the
/// focus goes.
struct PanelTitle: View {
    /// The item's title as the engine has it.
    let text: String
    /// Takes the caret as it appears (a new item's, from the toolbar).
    let autofocus: Bool
    /// Asked to take the caret: as it appears, or when this turns on
    /// (`ItemPanel.editTitle`); `editTaken` once it has.
    var edit = false
    var editTaken: () -> Void = {}
    /// Return, not the focus going elsewhere, ended the edit.
    var returned: (() -> Void)?
    let commit: (String) -> Void
    @State private var draft: String
    @FocusState private var focused: Bool

    init(
        text: String, autofocus: Bool = false, edit: Bool = false, editTaken: @escaping () -> Void = {},
        returned: (() -> Void)? = nil, commit: @escaping (String) -> Void
    ) {
        self.text = text
        self.autofocus = autofocus
        self.edit = edit
        self.editTaken = editTaken
        self.returned = returned
        self.commit = commit
        _draft = State(initialValue: text)
    }

    var body: some View {
        // A vertical field can draw one line short when unfocused. For
        // linked titles keep the same styled glyphs through focus changes:
        // the native field draws the selection and caret and handles input.
        let links = TitleLink.find(in: draft)
        let linked = !links.isEmpty
        ZStack(alignment: .topLeading) {
            field
                .foregroundStyle(focused && !linked ? ink : .clear)
            Text(TitleLink.styled(draft, links: links))
                .foregroundStyle(ink)
                .opacity(focused && !linked ? 0 : 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .font(.title2.weight(.medium))
        .overlay {
            if linked {
                TitleLinks(text: draft, links: links, focused: focused)
            }
        }
    }

    /// `text_primary`, a closed item's too: only its rows dim.
    private var ink: Color { .textPrimary }

    private var field: some View {
        TextField("Title", text: $draft, axis: .vertical)
            .textFieldStyle(.plain)
            .focused($focused)
            .onSubmit { submit() }
            .onChange(of: draft) {
                // A title is one line: a break typed or pasted in is a
                // space, and a typed one is Return.
                guard draft.contains(where: \.isNewline) else { return }
                draft = draft.split(whereSeparator: \.isNewline).joined(separator: " ")
                submit()
            }
            .onChange(of: focused) { if !focused { finish() } }
            // After the appearing pass: the focus set inside it is lost.
            .onAppear {
                if autofocus || edit { DispatchQueue.main.async { takeCaret() } }
            }
            .onChange(of: edit) { if edit { DispatchQueue.main.async { takeCaret() } } }
            // Changed elsewhere (another device, an undo): shown,
            // unless this one is being typed in.
            .onChange(of: text) { if !focused { draft = text } }
    }

    private func takeCaret() {
        focused = true
        if edit { editTaken() }
    }

    /// Return: the edit is done, and the keyboard goes back to where
    /// it came from (the rows), if the owner says where.
    private func submit() {
        focused = false
        returned?()
    }

    private func finish() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == text {
            draft = text
        } else {
            draft = trimmed
            commit(trimmed)
        }
    }
}

/// Copies a place as one line ("Name, address"), a tick for a moment
/// after.
private struct PlaceCopyButton: View {
    let text: String
    @State private var copied = false

    /// The name and the address on one line: the address's lines
    /// joined by commas, the name left out when the address already
    /// starts with it (a place picked as an address).
    static func line(label: String, address: String) -> String {
        let flat = address
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
        let name = label.trimmingCharacters(in: .whitespaces)
        if name.isEmpty || flat.lowercased().hasPrefix(name.lowercased()) { return flat }
        return "\(name), \(flat)"
    }

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.caption)
                .foregroundStyle(.textSecondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverCircle()
        .help("Copy")
        .accessibilityLabel(copied ? "Copied" : "Copy")
    }
}
