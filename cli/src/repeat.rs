//! The days a repeating event falls on (`spec/events-plan.md`
//! "Repeating events"). One item is stored and nothing is written per
//! occurrence, so every read works them out from the item's `when` and
//! its rule. The same rules as the web's `js/web/src/repeat.ts`: a
//! monthly event skips a month without its date, and a weekday event
//! dated on a weekend first falls on the Monday after.
//!
//! Days are `YYYY-MM-DD`, a `when` is that or `YYYY-MM-DDTHH:MM`, on
//! this device's clock. One that does not parse has no occurrences and
//! is moved nowhere.

use chrono::{Datelike, Days, Local, Months, NaiveDate, Weekday};
use monoplan_core::{ItemView, Repeat};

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

/// The date `date` of the month `n` months after `day`'s; `None` when
/// that month has no such date.
fn date_in_month(day: NaiveDate, n: i32, date: u32) -> Option<NaiveDate> {
    let first = day.with_day(1)?;
    let months = Months::new(n.unsigned_abs());
    if n < 0 {
        first.checked_sub_months(months)?
    } else {
        first.checked_add_months(months)?
    }
    .with_day(date)
}

fn months_between(from: NaiveDate, to: NaiveDate) -> i32 {
    (to.year() - from.year()) * 12 + to.month() as i32 - from.month() as i32
}

fn is_weekend(day: NaiveDate) -> bool {
    matches!(day.weekday(), Weekday::Sat | Weekday::Sun)
}

fn occurrences(start: NaiveDate, rule: Repeat, from: NaiveDate, to: NaiveDate) -> Vec<NaiveDate> {
    let mut out = Vec::new();
    if rule == Repeat::Monthly {
        for n in months_between(start, from).max(0)..=months_between(start, to) {
            if let Some(day) = date_in_month(start, n, start.day())
                && day >= from
                && day <= to
            {
                out.push(day);
            }
        }
        return out;
    }
    let step: u64 = if rule == Repeat::Weekly { 7 } else { 1 };
    let ahead = u64::try_from((from - start).num_days()).unwrap_or(0);
    let mut next = start.checked_add_days(Days::new(ahead.div_ceil(step) * step));
    while let Some(day) = next.filter(|d| *d <= to) {
        if rule != Repeat::Weekdays || !is_weekend(day) {
            out.push(day);
        }
        next = day.checked_add_days(Days::new(step));
    }
    out
}

/// The days from `from` to `to`, both included, an occurrence starts
/// on, in order. None is before the `when` itself.
pub fn occurrence_days(when: &str, rule: Repeat, from: &str, to: &str) -> Vec<String> {
    let (Some((start, _)), Some(from), Some(to)) = (split(when), parse(from), parse(to)) else {
        return Vec::new();
    };
    occurrences(start, rule, from, to)
        .into_iter()
        .map(stamp)
        .collect()
}

/// The longest wait between two occurrences of any rule: a monthly
/// event on the 31st across a month without one.
const MAX_GAP_DAYS: u64 = 62;

/// The `when` of the first occurrence starting on or after `day`.
pub fn next_occurrence(when: &str, rule: Repeat, day: &str) -> Option<String> {
    let (start, time) = split(when)?;
    let from = parse(day)?.max(start);
    let to = from.checked_add_days(Days::new(MAX_GAP_DAYS))?;
    let next = *occurrences(start, rule, from, to).first()?;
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

/// A repeating event's next occurrence from today on, as a `when`:
/// what a row away from the calendar shows for its date. `None` on an
/// item that does not repeat.
pub fn next_when(item: &ItemView) -> Option<String> {
    let today = stamp(Local::now().date_naive());
    next_occurrence(item.when.as_deref()?, item.repeat?, &today)
}

/// The series' `when` once its occurrence on the day `from` is moved to
/// the day `to`: the whole series moves, its first day by as much. A
/// weekday event stays on weekdays, so a move to another day leaves it
/// be; a monthly one takes the date it was dropped on. The clock time
/// is kept.
pub fn move_series(when: &str, rule: Repeat, from: &str, to: &str) -> String {
    let moved = || {
        let (start, time) = split(when)?;
        let (from, to) = (parse(from)?, parse(to)?);
        let day = match rule {
            _ if from == to => return None,
            Repeat::Weekdays => return None,
            Repeat::Monthly => {
                // The next month has the date when this one does not
                // (31 days never miss twice running).
                let n = months_between(from, to);
                date_in_month(start, n, to.day())
                    .or_else(|| date_in_month(start, n + 1, to.day()))?
            }
            Repeat::Daily | Repeat::Weekly => start.checked_add_signed(to - from)?,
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
            occurrence_days("2026-09-11", Repeat::Weekdays, "2026-09-01", "2026-09-15"),
            ["2026-09-11", "2026-09-14", "2026-09-15"]
        );
        assert_eq!(
            next_occurrence("2026-09-12T09:00", Repeat::Weekdays, "2026-09-12").as_deref(),
            Some("2026-09-14T09:00")
        );
    }

    #[test]
    fn weekly_and_daily_keep_their_step_from_any_day() {
        assert_eq!(
            occurrence_days(
                "2026-08-26T10:00",
                Repeat::Weekly,
                "2026-09-03",
                "2026-09-16"
            ),
            ["2026-09-09", "2026-09-16"]
        );
        assert_eq!(
            occurrence_days("2026-08-26", Repeat::Daily, "2026-08-20", "2026-08-27"),
            ["2026-08-26", "2026-08-27"]
        );
        assert!(
            occurrence_days("2026-08-26", Repeat::Daily, "2026-08-01", "2026-08-25").is_empty()
        );
    }

    #[test]
    fn monthly_skips_a_month_without_the_date() {
        assert_eq!(
            occurrence_days("2027-01-31", Repeat::Monthly, "2027-01-01", "2027-06-01"),
            ["2027-01-31", "2027-03-31", "2027-05-31"]
        );
        assert_eq!(
            next_occurrence("2027-01-31", Repeat::Monthly, "2027-02-01").as_deref(),
            Some("2027-03-31")
        );
    }

    #[test]
    fn the_next_start_is_not_one_already_gone_by() {
        let next = |now| next_start("2026-08-26T10:00", Repeat::Weekly, now);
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
                Repeat::Weekly,
                "2026-09-16",
                "2026-09-18"
            ),
            "2026-09-04T10:00"
        );
        assert_eq!(
            moved("2026-09-02", Repeat::Daily, "2026-09-16", "2026-09-15"),
            "2026-09-01"
        );
        assert_eq!(
            moved("2026-09-02", Repeat::Weekdays, "2026-09-16", "2026-09-18"),
            "2026-09-02"
        );
        assert_eq!(
            moved("2027-01-28", Repeat::Monthly, "2027-02-28", "2027-03-01"),
            "2027-02-01"
        );
        assert_eq!(
            moved("2027-02-15", Repeat::Monthly, "2027-03-15", "2027-03-31"),
            "2027-03-31"
        );
    }
}
