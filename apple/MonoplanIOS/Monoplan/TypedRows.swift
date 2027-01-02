// What the app derives from the engine's generated records
// (`MonoplanCore`; spec/swift-bindings-plan.md): the predicates,
// labels and groupings the views share, which the records themselves do
// not carry.

import Foundation
import MonoplanCore
import MonoplanMacKit

/// What an item with no list is filed under, by whether it has a
/// date: Inbox holds only undated items, a dated one lives on the
/// Calendar (spec/inbox-plan.md "Membership"). A label only: the list
/// id is `inbox` either way.
enum NoList {
    static func label(dated: Bool) -> String { dated ? String(localized: "Calendar") : String(localized: "Inbox") }

    /// A list name the engine supplied, for display. The engine names
    /// "no list" in English ("Inbox", or "Calendar" for a dated item:
    /// `no_list_label` in crates/api/src/lists.rs); here it is said in the
    /// app's language. Any other list's name is the user's own.
    static func display(_ name: String?, listId: String?) -> String? {
        guard listId == "inbox", let name else { return name }
        return label(dated: name == "Calendar")
    }
}

/// A list at its place in a workspace's tree of lists.
struct ListTreeNode: Identifiable {
    let list: ListInfo
    /// 0 at top level, 1 under a parent. Never deeper.
    let depth: Int
    /// The active lists nested under this one, shown or folded away.
    let childCount: Int

    var id: String { list.id }
}

extension Array where Element == ListInfo {
    /// The lists a workspace's index shows: active ones, in the doc's
    /// order, without the reserved id (which has no `ListMeta` row of
    /// its own; a row carrying it is not a second Inbox).
    var userLists: [ListInfo] {
        filter { $0.archivedAt == nil && $0.id != "inbox" }
    }

    /// The lists a workspace's index shows, in tree order
    /// (spec/nested-lists-plan.md): each top-level list in the doc's
    /// order, followed by the lists nested under it. The core resolved
    /// who is under whom (`ListInfo.parent`); the order is the Kit's
    /// `ListTree`. A folded parent's children are left out.
    func tree(folded: (String) -> Bool = { _ in false }) -> [ListTreeNode] {
        let lists = userLists
        let byId = Dictionary(lists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ListTree.rows(lists.map { ListTreeEntry(id: $0.id, parent: $0.parent) }, folded: folded)
            .compactMap { row in byId[row.id].map { ListTreeNode(list: $0, depth: row.depth, childCount: row.childCount) } }
    }

    /// List id → display name. The reserved id first, so a user-created
    /// list can never shadow it and an empty read still names Inbox.
    var names: [String: String] {
        var names = ["inbox": String(localized: "Inbox")]
        for row in self where names[row.id] == nil {
            names[row.id] = row.name
        }
        return names
    }
}

extension ItemState {
    /// Done or Cancelled: nothing left to do.
    var isClosed: Bool { self == .done || self == .cancelled }

    var label: String {
        switch self {
        case .backlog: return String(localized: "Backlog")
        case .todo: return String(localized: "To do")
        case .inProgress: return String(localized: "In progress")
        case .review: return String(localized: "Review")
        case .done: return String(localized: "Done")
        case .cancelled: return String(localized: "Cancelled")
        }
    }
}

extension HitState {
    /// The workflow state a hit's checkbox shows; a binned item's is
    /// masked, so it reads as not done.
    var itemState: ItemState {
        switch self {
        case .backlog, .binned: return .backlog
        case .todo: return .todo
        case .inProgress: return .inProgress
        case .review: return .review
        case .done: return .done
        case .cancelled: return .cancelled
        }
    }
}

extension SyncState {
    /// The browser footer's fold of the two facts
    /// (js/web/src/syncFacts.tsx).
    enum Level: Equatable {
        case offline
        case syncing
        case synced
    }

    /// A local-only workspace is quiet, like a synced one.
    var level: Level {
        if localOnly { return .synced }
        // Forked reads as offline: nothing of it is reaching the server.
        if !online || !forked.isEmpty { return .offline }
        return pending ? .syncing : .synced
    }

    /// One line for any state: "Syncing…", "Synced · 2m ago", or the
    /// offline notice (`SyncStatus::offline_notice` in crates/engine/src/status.rs).
    func line(now: Date = Date()) -> String {
        if localOnly { return String(localized: "Local workspace · not synced") }
        // A workspace's copy on this device has forked from the
        // server's and stopped syncing (`SyncStatus::forked` in
        // crates/engine/src/status.rs, spec/sync-protocol.md "Fork check"). Reset is
        // sign out and in.
        if !forked.isEmpty {
            return String(localized: "This device’s copy can no longer sync. Export it, or reset it from the server.")
        }
        switch level {
        case .syncing:
            return String(localized: "Syncing…")
        case .synced:
            if let at = lastSyncedAt { return String(localized: "Synced · \(Self.ago(since: at, now: now)) ago") }
            return String(localized: "Synced")
        case .offline:
            var line = String(localized: "Offline · never synced")
            if let at = lastSyncedAt { line = String(localized: "Offline · last synced \(Self.ago(since: at, now: now)) ago") }
            if let offlineReason { line += " · \(offlineReason)" }
            return line
        }
    }

    /// `12s`, `3m`, `2h`, `5d`: the CLI's `ago` (crates/engine/src/status.rs).
    static func ago(since millis: Int64, now: Date) -> String {
        let secs = max(0, Int(now.timeIntervalSince1970) - Int(millis / 1000))
        if secs < 60 { return String(localized: "\(secs)s") }
        if secs < 3600 { return String(localized: "\(secs / 60)m") }
        if secs < 86_400 { return String(localized: "\(secs / 3600)h") }
        return String(localized: "\(secs / 86_400)d")
    }
}

extension AgendaEntry {
    /// The row's identity within its day, across workspaces.
    var key: String { "\(docId ?? "")/\(id)" }
    var isDone: Bool { state == .done }
    /// The row shows a clock time: its `when` carries one.
    var isTimed: Bool { (when?.count ?? 0) >= 16 }

    /// The row's text is muted: a done row, and an event's own row on
    /// a day gone by, done or not (`past`, worked out by the engine, as
    /// whether the row leads with a checkbox is: `showsCheck`).
    var isMuted: Bool {
        isDone || past
    }

    /// The row's checkbox does nothing: a cancelled event's, which is
    /// the one event row with a box (`showsCheck`), there to say what
    /// was called off (spec/events-plan.md).
    var checkIsReadOnly: Bool {
        event && state == .cancelled
    }

    /// The quick moves the row's menu offers (`ItemRowMenu`): an
    /// overdue row goes to today or tomorrow, a row on today to
    /// tomorrow, and any other row nowhere. Only an open row. The clock
    /// time is kept, as a pick in the date editor keeps it.
    /// A later day's row of a span offers none: a move is of the
    /// start, which that row is not on. Nor does a repeating event's
    /// row, whose `when` is one occurrence's and not the item's.
    var quickMoves: [WhenMove] {
        if repeats != nil { return [] }
        if let span, span.day > 1 { return [] }
        return WhenMove.offers(for: self, today: WhenText.today(), tomorrow: WhenText.today(plus: 1))
    }
}

/// One quick move of an item's planned date: where to, and the `when`
/// that puts it there.
struct WhenMove: Equatable {
    enum Day { case today, tomorrow }
    let day: Day
    let when: String

    static func offers(for row: AgendaEntry, today: String, tomorrow: String) -> [WhenMove] {
        guard !row.state.isClosed, let when = row.when, when.count >= 10 else { return [] }
        let day = String(when.prefix(10))
        let time = String(when.dropFirst(10))
        if day == today {
            return [WhenMove(day: .tomorrow, when: tomorrow + time)]
        }
        // A past day in the overdue tone: a task that slipped. A span
        // still running, or an event gone by, has nothing to catch up.
        if day < today, row.tone == .overdue {
            return [WhenMove(day: .today, when: today + time), WhenMove(day: .tomorrow, when: tomorrow + time)]
        }
        return []
    }
}

extension BinEntry {
    /// The row's identity across workspaces.
    var key: String { "\(docId ?? "")/\(id)" }
    var ref: ItemRef { ItemRef(docId: docId, itemId: id, title: text) }
}

extension AssignedEntry {
    /// The row's identity across workspaces.
    var key: String { "\(docId ?? "")/\(item.id)" }
    var ref: ItemRef { ItemRef(docId: docId, itemId: item.id, title: item.text) }
}

extension InboxEntry {
    /// The row's identity across workspaces.
    var key: String { "\(docId ?? "")/\(item.id)" }
    var ref: ItemRef { ItemRef(docId: docId, itemId: item.id, title: item.text) }
}

extension DoneEntry {
    /// The row's identity across workspaces.
    var key: String { "\(docId ?? "")/\(item.id)" }
    var ref: ItemRef { ItemRef(docId: docId, itemId: item.id, title: item.text) }
}

extension ItemState {
    /// The state as a search row has it, for an item that is not
    /// binned.
    var hitState: HitState {
        switch self {
        case .backlog: return .backlog
        case .todo: return .todo
        case .inProgress: return .inProgress
        case .review: return .review
        case .done: return .done
        case .cancelled: return .cancelled
        }
    }
}

extension FindHit {
    /// The row's identity across workspaces and kinds: an id is unique
    /// only within its doc.
    var key: String { "\(docId ?? "")/\(kind)/\(id)" }
    var isBinned: Bool { state == .binned }
}

extension LocatedItem {
    /// The row's identity across workspaces: an item id alone can be
    /// in two docs for a moment while it moves between them.
    var key: String { "\(docId ?? "")/\(item.id)" }
    var id: String { item.id }
    var text: String { item.text }
}

/// An item's page reads its row's fields as its own.
extension ItemInfo {
    var id: String { item.id }
    var text: String { item.text }
    var listId: String { item.listId }
    var state: ItemState { item.state }
    var lifecycleAt: Int64 { item.lifecycleAt }
    var createdAt: Int64 { item.createdAt }
    var doneAt: Int64? { item.doneAt }
    var binnedAt: Int64? { item.binnedAt }
    /// Account id of the member the item is assigned to, when it is.
    var assignee: String? { item.assignee }
    var when: String? { item.when }
    /// The IANA zone a timed `when` is fixed to; nil is floating
    /// (spec/calendar-plan.md "Fixed instants").
    var whenZone: String? { item.whenZone }
    var whenSuggested: String? { item.whenSuggested }
    /// An event (spec/events-plan.md): it happens on its date, so
    /// the date goes by instead of going overdue.
    var event: Bool { item.event }
    /// How the event repeats, when it does; `when` is then its first
    /// occurrence's.
    var repeats: RepeatRule? { item.repeats }
    /// Whole minutes, when set.
    var duration: Int? { item.duration.map(Int.init) }
    var place: Place? { item.place }

    var isTimed: Bool { (when?.count ?? 0) >= 16 }

    /// The suggestion to ask about: only on an open item with no date
    /// (a date is a plan; a closed or binned item has none to make, and
    /// a suggestion left beside a set `when` is ignored).
    var pendingSuggestion: String? {
        when == nil && binnedAt == nil && closedAt == nil ? whenSuggested : nil
    }

    /// The list's display name: the doc's, else the reserved label.
    var listLabel: String {
        if listId == "inbox" { return NoList.label(dated: when != nil) }
        return listName ?? listId
    }

    /// When the item was closed, while it is: the completion stamp for
    /// Done (falling back to the register's transition), the register's
    /// own instant for Cancelled, which stamps nothing.
    var closedAt: Int64? {
        switch state {
        case .done: return doneAt ?? lifecycleAt
        case .cancelled: return lifecycleAt
        default: return nil
        }
    }
}

/// The Done lens's rows as its page wants them: the keys in order, a
/// header's before the rows of each stretch of time (today, yesterday,
/// the rest of this week, then month by month), and each row by its
/// key. Built once per read, off the main thread: the page asks for a
/// row each time one scrolls in, out of thousands.
struct DoneRows {
    let keys: [String]
    let byKey: [String: DoneEntry]
    /// Each header's words, by its key.
    let headers: [String: String]

    /// `rows` come newest first.
    init(_ rows: [DoneEntry], now: Date = Date(), calendar: Calendar = .current) {
        var keys: [String] = [], headers: [String: String] = [:]
        keys.reserveCapacity(rows.count)
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let week = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? today
        // When the stretch under way began: a row before it opens the next.
        var start = Date.distantFuture
        for row in rows {
            let at = Date(timeIntervalSince1970: TimeInterval(row.item.lifecycleAt) / 1000)
            if at < start {
                let key: String, title: String
                if at >= today {
                    (start, key, title) = (today, "today", String(localized: "Today"))
                } else if at >= yesterday {
                    (start, key, title) = (yesterday, "yesterday", String(localized: "Yesterday"))
                } else if at >= week {
                    (start, key, title) = (week, "week", String(localized: "This week"))
                } else {
                    start = calendar.dateInterval(of: .month, for: at)?.start ?? calendar.startOfDay(for: at)
                    key = "\(Int(start.timeIntervalSince1970))"
                    title = Self.month(at, now: now, calendar: calendar)
                }
                // No row's key: those have a "/".
                keys.append("header:" + key)
                headers["header:" + key] = title
            }
            keys.append(row.key)
        }
        self.keys = keys
        self.headers = headers
        byKey = Dictionary(rows.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// "December", or "Dec 2025" once the year is not this one. Some
    /// languages write months small, which a header is not.
    private static func month(_ date: Date, now: Date, calendar: Calendar) -> String {
        let name = calendar.isDate(date, equalTo: now, toGranularity: .year)
            ? date.formatted(.dateTime.month(.wide))
            : date.formatted(.dateTime.month(.abbreviated).year())
        return name.prefix(1).localizedUppercase + name.dropFirst()
    }
}

extension SuggestionChange {
    /// What the Kit's `WhenSuggest.edit` decided, as the engine takes
    /// it. The one Kit request type the app still meets: the helper
    /// returns the generated enum once the Kit depends on
    /// `MonoplanCore` (spec/swift-bindings-plan.md, phase 4).
    init(_ edit: SuggestionEdit) {
        switch edit {
        case .keep: self = .keep
        case .clear: self = .clear
        case .set(let when): self = .set(when: when)
        }
    }
}
