// Reminders (spec/reminders.md): which notifications a device has
// pending, from the items that have a time ahead and the device's one
// setting. Pure data here; `ReminderScheduler` hands the plan to the
// system's notification centre.

import Foundation

/// The device's one reminder setting, for every item with a time,
/// event or task alike. A device preference: never synced, never in a
/// doc. It starts off: a device reminds about nothing until it is
/// asked to. The raw value is what `UserDefaults` holds.
public enum ReminderSetting: String, CaseIterable, Sendable {
    case atTime = "0"
    case tenMinutes = "10"
    case off

    /// `UserDefaults` key; absent reads as the default.
    public static let key = "reminders"
    public static let defaultValue = ReminderSetting.off

    /// Minutes ahead of the start; nil for none.
    public var lead: Int? {
        switch self {
        case .atTime: return 0
        case .tenMinutes: return 10
        case .off: return nil
        }
    }

    public static func load(from defaults: UserDefaults = .standard) -> ReminderSetting {
        defaults.string(forKey: key).flatMap(ReminderSetting.init) ?? defaultValue
    }
}

/// An item a reminder may be for: a row of `Engine.reminders`.
public struct ReminderSource: Equatable, Sendable {
    public let docId: String?
    public let itemId: String
    /// The item's list: where its row is, for the app that opens it.
    public let listId: String
    public let title: String
    /// `YYYY-MM-DDTHH:MM`, floating.
    public let when: String

    public init(docId: String?, itemId: String, listId: String, title: String, when: String) {
        self.docId = docId
        self.itemId = itemId
        self.listId = listId
        self.title = title
        self.when = when
    }
}

/// One notification to have pending.
public struct PlannedReminder: Equatable, Sendable {
    public let docId: String?
    public let itemId: String
    public let listId: String
    public let title: String
    /// Minutes ahead of the item's start that it fires.
    public let lead: Int
    /// When it fires, as wall-clock fields with no time zone: a
    /// floating time fires at that hour wherever the device then is.
    public let fire: DateComponents
    /// When its item starts, in the same wall-clock fields: what a
    /// reminder that fires ahead says ("Today at 14:30").
    public let start: DateComponents

    /// One per item: an item has one time, so one reminder.
    public var identifier: String { "reminder/\(docId ?? "")/\(itemId)" }
}

public enum Reminders {
    /// The most the system keeps pending for one app is 64; the plan
    /// stops short of it. What is cut is the furthest off, and comes
    /// back in as the nearer ones fire.
    public static let limit = 60

    /// What to have pending at `now`, unless the setting is off: each
    /// source whose firing time is still ahead, soonest first, up to
    /// `limit`.
    public static func plan(
        _ sources: [ReminderSource], setting: ReminderSetting, now: Date = Date(),
        calendar: Calendar = .current, limit: Int = Reminders.limit
    ) -> [PlannedReminder] {
        let fields: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute]
        guard let lead = setting.lead else { return [] }
        var planned: [(at: Date, reminder: PlannedReminder)] = []
        for source in sources {
            guard source.when.count >= 16,
                  let start = Agenda.start(of: source.when, calendar: calendar),
                  let at = calendar.date(byAdding: .minute, value: -lead, to: start),
                  at > now
            else { continue }
            planned.append((
                at,
                PlannedReminder(
                    docId: source.docId, itemId: source.itemId, listId: source.listId, title: source.title,
                    lead: lead,
                    fire: calendar.dateComponents(fields, from: at),
                    start: calendar.dateComponents(fields, from: start)
                )
            ))
        }
        planned.sort { ($0.at, $0.reminder.identifier) < ($1.at, $1.reminder.identifier) }
        return planned.prefix(limit).map(\.reminder)
    }

    /// Whether a reminder delivered at `delivered`, `lead` minutes
    /// ahead of its item, is over at `now`: the item has started, and
    /// what was a notice of it is now late. One with no lead never is.
    public static func spent(delivered: Date, lead: Int, now: Date = Date()) -> Bool {
        lead > 0 && now >= delivered.addingTimeInterval(TimeInterval(lead * 60))
    }
}
