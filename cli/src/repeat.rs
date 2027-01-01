//! The days a repeating event falls on (`spec/events-plan.md`
//! "Repeating events"). One item is stored and nothing is written per
//! occurrence, so every read works them out from the item's `when` and
//! its rule. The same rules as the web's `js/web/src/repeat.ts`: the
//! event begins at its `when`, or on the first day after it the rule
//! names; a month without the rule's date is skipped.
//!
//! Days are `YYYY-MM-DD`, a `when` is that or `YYYY-MM-DDTHH:MM`, on
//! this device's clock. One that does not parse has no occurrences and
//! is moved nowhere.

use chrono::{Datelike, Days, Local, Months, NaiveDate};
use monoplan_core::ItemView;
use monoplan_core::repeat::{End, Every, NthWeekday, Repeat};

fn parse(day: &str) -> Option<NaiveDate> {
    NaiveDate::parse_from_str(day, "%Y-%m-%d").ok()
}

fn stamp(day: NaiveDate) -> String {
    day.format("%Y-%m-%d").to_string()
}

/// A `when` as its day and the rest (`THH:MM`, or nothing).
fn split(when: &str) -> Option<(NaiveDate, &str)> {
    Some((parse(when.get(..10)?)?, &when[10..]))
}

/// The first of the month `n` months after `day`'s.
fn month_from(day: NaiveDate, n: i32) -> Option<NaiveDate> {
    let first = day.with_day(1)?;
    let months = Months::new(n.unsigned_abs());
    if n < 0 {
        first.checked_sub_months(months)
    } else {
        first.checked_add_months(months)
    }
}

fn months_between(from: NaiveDate, to: NaiveDate) -> i32 {
    (to.year() - from.year()) * 12 + to.month() as i32 - from.month() as i32
}

/// The day `on` names in the month beginning on `first`.
fn nth_in_month(first: NaiveDate, on: NthWeekday) -> Option<NaiveDate> {
    let weekday = |day: NaiveDate| day.weekday().num_days_from_monday();
    let wanted = u32::from(on.weekday);
    if on.nth < 0 {
        let last = first.checked_add_months(Months::new(1))?.pred_opt()?;
        let back = (weekday(last) + 7 - wanted) % 7;
        return last.checked_sub_days(Days::new(u64::from(back)));
    }
    let ahead = (wanted + 7 - weekday(first)) % 7 + 7 * (u32::from(on.nth.unsigned_abs()) - 1);
    first.checked_add_days(Days::new(u64::from(ahead)))
}

/// Days no calendar reaches: where working a rule out stops.
const LAST_YEAR: i32 = 9999;

/// The days the rule falls on from `from`, in order, its end left
/// aside. None is before `start`.
fn endless(start: NaiveDate, rule: Repeat, from: NaiveDate) -> Box<dyn Iterator<Item = NaiveDate>> {
    let from = from.max(start);
    let interval = u64::from(rule.interval.max(1));
    let ahead = |base: NaiveDate| u64::try_from((from - base).num_days()).unwrap_or(0);
    // Every `step` days from `start`.
    let every = move |step: u64| {
        let first = start.checked_add_days(Days::new(ahead(start).div_ceil(step) * step));
        std::iter::successors(first, move |day| day.checked_add_days(Days::new(step)))
    };
    // Every `step` months from the month `base` is in.
    let monthly =
        move |base: NaiveDate, step: i32, day_in: Box<dyn Fn(NaiveDate) -> Option<NaiveDate>>| {
            let n = months_between(base, from).max(0) / step;
            (n..)
                .map_while(move |n| month_from(base, n.checked_mul(step)?))
                .take_while(|first| first.year() <= LAST_YEAR)
                .filter_map(day_in)
                .filter(move |day| *day >= from)
        };
    let months = i32::from(rule.interval.max(1));
    let on_date = move || Box::new(move |first: NaiveDate| first.with_day(start.day()));
    match rule.every {
        Every::Day => Box::new(every(interval)),
        Every::Week(None) => Box::new(every(7 * interval)),
        Every::Week(Some(days)) => {
            // The days of every `interval`th week, from the Monday of
            // the start's own.
            let monday = start - Days::new(u64::from(start.weekday().num_days_from_monday()));
            let step = 7 * interval;
            Box::new(
                (ahead(monday) / step..)
                    .map_while(move |n| monday.checked_add_days(Days::new(n * step)))
                    .flat_map(move |week| {
                        days.iter()
                            .filter_map(move |d| week.checked_add_days(Days::new(u64::from(d))))
                    })
                    .filter(move |day| *day >= from),
            )
        }
        Every::Month(None) => Box::new(monthly(start, months, on_date())),
        Every::Month(Some(on)) => Box::new(monthly(
            start,
            months,
            Box::new(move |first| nth_in_month(first, on)),
        )),
        Every::Year(None) => Box::new(monthly(start, 12 * months, on_date())),
        Every::Year(Some((month, on))) => Box::new(monthly(
            start
                .with_day(1)
                .and_then(|d| d.with_month(u32::from(month)))
                .unwrap_or(start),
            12 * months,
            Box::new(move |first| nth_in_month(first, on)),
        )),
    }
}

/// The last day an occurrence may start on; `None` without an end, or
/// with one past the last year. The first occurrence always happens, so
/// that no event is on no day.
fn last_day(start: NaiveDate, rule: Repeat) -> Option<NaiveDate> {
    let until = match rule.end? {
        End::Until(day) => day,
        End::Count(n) => return endless(start, rule, start).nth(usize::from(n.max(1)) - 1),
    };
    let until = NaiveDate::from_ymd_opt(
        i32::from(until.year()),
        until.month().unsigned_abs().into(),
        until.day().unsigned_abs().into(),
    )?;
    Some(until.max(endless(start, rule, start).next()?))
}

/// The days an occurrence starts on from `from`, in order.
fn occurrences(start: NaiveDate, rule: Repeat, from: NaiveDate) -> impl Iterator<Item = NaiveDate> {
    let last = last_day(start, rule);
    endless(start, rule, from).take_while(move |day| last.is_none_or(|last| *day <= last))
}

/// The days from `from` to `to`, both included, an occurrence starts
/// on, in order. None is before the `when` itself.
pub fn occurrence_days(when: &str, rule: Repeat, from: &str, to: &str) -> Vec<String> {
    let (Some((start, _)), Some(from), Some(to)) = (split(when), parse(from), parse(to)) else {
        return Vec::new();
    };
    occurrences(start, rule, from)
        .take_while(|day| *day <= to)
        .map(stamp)
        .collect()
}

/// The `when` of the first occurrence starting on or after `day`;
/// `None` once the repeat has ended.
pub fn next_occurrence(when: &str, rule: Repeat, day: &str) -> Option<String> {
    let (start, time) = split(when)?;
    let next = occurrences(start, rule, parse(day)?).next()?;
    Some(stamp(next) + time)
}

/// The `when` of the first occurrence starting at or after `now`
/// (`YYYY-MM-DDTHH:MM`), of a timed event.
pub fn next_start(when: &str, rule: Repeat, now: &str) -> Option<String> {
    let today = now.get(..10)?;
    let next = next_occurrence(when, rule, today)?;
    if next.as_str() >= now {
        return Some(next);
    }
    let tomorrow = parse(today)?.succ_opt()?;
    next_occurrence(when, rule, &stamp(tomorrow))
}

/// The occurrence a row away from the calendar shows for its date, as a
/// `when`: the next from `today` on, or the last of a repeat that has
/// ended.
fn shown(when: &str, rule: Repeat, today: &str) -> Option<String> {
    next_occurrence(when, rule, today).or_else(|| {
        let (start, time) = split(when)?;
        let last = occurrences(start, rule, start).last()?;
        Some(stamp(last) + time)
    })
}

/// [`shown`] for an item today. `None` on one that does not repeat.
pub fn next_when(item: &ItemView) -> Option<String> {
    let today = stamp(Local::now().date_naive());
    shown(item.when.as_deref()?, item.repeat?, &today)
}

/// The series' `when` once its occurrence on the day `from` is moved to
/// the day `to`: the whole series moves, its first day by as much. A
/// rule that names its weekdays stays on them, so a move to another day
/// leaves it be; one on a date takes the date it was dropped on. The
/// rule's end day stays where it is, a count is from the new first day,
/// and the clock time is kept.
pub fn move_series(when: &str, rule: Repeat, from: &str, to: &str) -> String {
    let moved = || {
        let (start, time) = split(when)?;
        let (from, to) = (parse(from)?, parse(to)?);
        if from == to || rule.names_weekdays() {
            return None;
        }
        let day = match rule.every {
            Every::Day | Every::Week(_) => start.checked_add_signed(to - from)?,
            Every::Month(_) | Every::Year(_) => {
                // The first month of the series to have the date: `to`
                // is in one that does.
                let years = if matches!(rule.every, Every::Year(_)) {
                    12
                } else {
                    1
                };
                let step = years * i32::from(rule.interval.max(1));
                let n = months_between(from, to);
                let reach = months_between(start, from).max(0) / step;
                (0..=reach).find_map(|k| month_from(start, n + k * step)?.with_day(to.day()))?
            }
        };
        Some(stamp(day) + time)
    };
    moved().unwrap_or_else(|| when.to_string())
}

// The cases of the web's `js/web/test/repeat.test.ts`.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn weekdays_leave_the_weekend_out_and_start_on_monday_from_one() {
        assert_eq!(
            occurrence_days("2026-09-11", Repeat::WEEKDAYS, "2026-09-01", "2026-09-15"),
            ["2026-09-11", "2026-09-14", "2026-09-15"]
        );
        assert_eq!(
            next_occurrence("2026-09-12T09:00", Repeat::WEEKDAYS, "2026-09-12").as_deref(),
            Some("2026-09-14T09:00")
        );
    }

    #[test]
    fn weekly_and_daily_keep_their_step_from_any_day() {
        assert_eq!(
            occurrence_days(
                "2026-08-26T10:00",
                Repeat::WEEKLY,
                "2026-09-03",
                "2026-09-16"
            ),
            ["2026-09-09", "2026-09-16"]
        );
        assert_eq!(
            occurrence_days("2026-08-26", Repeat::DAILY, "2026-08-20", "2026-08-27"),
            ["2026-08-26", "2026-08-27"]
        );
        assert!(
            occurrence_days("2026-08-26", Repeat::DAILY, "2026-08-01", "2026-08-25").is_empty()
        );
    }

    #[test]
    fn monthly_skips_a_month_without_the_date() {
        assert_eq!(
            occurrence_days("2027-01-31", Repeat::MONTHLY, "2027-01-01", "2027-06-01"),
            ["2027-01-31", "2027-03-31", "2027-05-31"]
        );
        assert_eq!(
            next_occurrence("2027-01-31", Repeat::MONTHLY, "2027-02-01").as_deref(),
            Some("2027-03-31")
        );
    }

    /// A rule from its stored form.
    fn rule(rule: &str) -> Repeat {
        Repeat::parse(rule).unwrap()
    }

    #[test]
    fn custom_rules_fall_on_their_days() {
        let days = |when, r, from, to| occurrence_days(when, rule(r), from, to);
        assert_eq!(
            days(
                "2026-09-09",
                "FREQ=DAILY;INTERVAL=3",
                "2026-09-10",
                "2026-09-16"
            ),
            ["2026-09-12", "2026-09-15"]
        );
        // A Wednesday: that week's Monday has gone by, and the week
        // after is skipped.
        assert_eq!(
            days(
                "2026-09-09",
                "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,FR",
                "2026-09-01",
                "2026-10-05"
            ),
            ["2026-09-11", "2026-09-21", "2026-09-25", "2026-10-05"]
        );
        assert_eq!(
            days(
                "2026-09-09",
                "FREQ=MONTHLY;BYDAY=2TU",
                "2026-09-01",
                "2026-11-30"
            ),
            ["2026-10-13", "2026-11-10"]
        );
        assert_eq!(
            days(
                "2026-09-09",
                "FREQ=MONTHLY;BYDAY=-1FR",
                "2026-10-01",
                "2026-11-30"
            ),
            ["2026-10-30", "2026-11-27"]
        );
        assert_eq!(
            days("2024-02-29", "FREQ=YEARLY", "2024-03-01", "2032-12-31"),
            ["2028-02-29", "2032-02-29"]
        );
        assert_eq!(
            days(
                "2026-12-01",
                "FREQ=YEARLY;BYMONTH=11;BYDAY=4TH",
                "2026-01-01",
                "2028-12-31"
            ),
            ["2027-11-25", "2028-11-23"]
        );
    }

    #[test]
    fn a_repeat_ends_but_always_happens_once() {
        let weekly = rule("FREQ=WEEKLY;UNTIL=20260916");
        assert_eq!(
            occurrence_days("2026-09-02", weekly, "2026-09-01", "2026-12-31"),
            ["2026-09-02", "2026-09-09", "2026-09-16"]
        );
        assert_eq!(next_occurrence("2026-09-02", weekly, "2026-09-17"), None);
        assert_eq!(
            shown("2026-09-02T10:00", weekly, "2026-09-17").as_deref(),
            Some("2026-09-16T10:00")
        );
        // Moved past its own end.
        assert_eq!(
            occurrence_days("2026-10-01", weekly, "2026-09-01", "2026-12-31"),
            ["2026-10-01"]
        );
    }

    #[test]
    fn a_count_is_of_the_days_the_rule_falls_on() {
        let days = |when, r| occurrence_days(when, rule(r), "2026-01-01", "2032-12-31");
        // A Wednesday: that week's Monday is not one of the three.
        let fortnightly = "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,FR;COUNT=3";
        assert_eq!(
            days("2026-09-09", fortnightly),
            ["2026-09-11", "2026-09-21", "2026-09-25"]
        );
        // Skipped months are not counted.
        assert_eq!(
            days("2027-01-31", "FREQ=MONTHLY;COUNT=3"),
            ["2027-01-31", "2027-03-31", "2027-05-31"]
        );
        assert_eq!(days("2026-09-09", "FREQ=DAILY;COUNT=1"), ["2026-09-09"]);
        // Counted from the first, wherever the reading starts.
        let fortnightly = rule(fortnightly);
        assert_eq!(
            occurrence_days("2026-09-09", fortnightly, "2026-09-22", "2026-12-31"),
            ["2026-09-25"]
        );
        assert_eq!(
            next_occurrence("2026-09-09", fortnightly, "2026-09-26"),
            None
        );
        assert_eq!(
            shown("2026-09-09T10:00", fortnightly, "2026-12-01").as_deref(),
            Some("2026-09-25T10:00")
        );
    }

    #[test]
    fn a_custom_rule_moves_by_its_own_step() {
        let moved = |when, r, from, to| move_series(when, rule(r), from, to);
        assert_eq!(
            moved(
                "2026-09-09",
                "FREQ=MONTHLY;BYDAY=2WE",
                "2026-10-14",
                "2026-10-15"
            ),
            "2026-09-09"
        );
        assert_eq!(
            moved("2027-03-01", "FREQ=YEARLY", "2028-03-01", "2028-02-29"),
            "2028-02-29"
        );
        assert_eq!(
            moved(
                "2027-01-15",
                "FREQ=MONTHLY;INTERVAL=3",
                "2027-07-15",
                "2027-08-31"
            ),
            "2027-05-31"
        );
    }

    #[test]
    fn the_next_start_is_not_one_already_gone_by() {
        let next = |now| next_start("2026-08-26T10:00", Repeat::WEEKLY, now);
        assert_eq!(
            next("2026-09-02T10:00").as_deref(),
            Some("2026-09-02T10:00")
        );
        assert_eq!(
            next("2026-09-02T10:01").as_deref(),
            Some("2026-09-09T10:00")
        );
    }

    #[test]
    fn a_move_takes_the_series_by_as_much_as_the_occurrence() {
        let moved = move_series;
        assert_eq!(
            moved(
                "2026-09-02T10:00",
                Repeat::WEEKLY,
                "2026-09-16",
                "2026-09-18"
            ),
            "2026-09-04T10:00"
        );
        assert_eq!(
            moved("2026-09-02", Repeat::DAILY, "2026-09-16", "2026-09-15"),
            "2026-09-01"
        );
        assert_eq!(
            moved("2026-09-02", Repeat::WEEKDAYS, "2026-09-16", "2026-09-18"),
            "2026-09-02"
        );
        assert_eq!(
            moved("2027-01-28", Repeat::MONTHLY, "2027-02-28", "2027-03-01"),
            "2027-02-01"
        );
        assert_eq!(
            moved("2027-02-15", Repeat::MONTHLY, "2027-03-15", "2027-03-31"),
            "2027-03-31"
        );
    }
}
