// What dropping a Calendar row on a day writes: the web's `dropOnDay`
// (`js/web/src/dayGroups.ts`; `spec/calendar-plan.md` "Reschedule").

import Foundation

public enum AgendaDrop: Equatable {
    /// The item's `when` becomes this.
    case when(String)

    /// The write for an item with this `when` dropped on `day`
    /// (`YYYY-MM-DD`): the `when` moves there, the clock time kept (its
    /// `duration` is not touched, so a span keeps its length). Nil when
    /// nothing would change, and for an item a drop does not move: a
    /// closed task (`closedTask`: done or cancelled, and not an event
    /// with a `when`) or one with no date. `weekdays`: a row of an event
    /// whose rule names its weekdays (`RepeatParts.namesWeekdays`), which
    /// a move to another day leaves as it is. Another repeating event's row writes its own move, and the
    /// engine moves the series by as much (`ItemWhen.from`).
    public static func write(
        when: String?, closedTask: Bool, weekdays: Bool = false, day: String
    ) -> AgendaDrop? {
        guard !closedTask, !weekdays, day.count == 10, let when, when.count >= 10 else { return nil }
        if when.prefix(10) == day { return nil }
        return .when(day + when.dropFirst(10))
    }
}
