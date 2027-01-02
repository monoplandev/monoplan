//! How an event repeats (`spec/events-plan.md` "Repeating events"): the
//! rule, and the `RRULE` body it is stored as. The days a rule falls on
//! are worked out by the clients (`crates/api/src/repeat.rs`,
//! `js/web/src/repeat.ts`).

use jiff::civil::Date;

/// The longest step between repeats, in the rule's own unit.
pub const MAX_REPEAT_INTERVAL: u8 = 99;

/// The most occurrences a rule can end after.
pub const MAX_REPEAT_COUNT: u16 = 999;

/// iCalendar's weekday codes, Monday first. A weekday is its index here.
const WEEKDAY_CODES: [&str; 7] = ["MO", "TU", "WE", "TH", "FR", "SA", "SU"];

/// A repeat rule. What it does not name (the weekday of a weekly rule,
/// the date of a monthly or yearly one) is read off the item's `when`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Repeat {
    pub every: Every,
    /// Every this many days, weeks, months or years, counted from the
    /// `when`'s own: `1..=MAX_REPEAT_INTERVAL`.
    pub interval: u8,
    /// `None` has no end.
    pub end: Option<End>,
}

/// When a repeat ends: one or the other, as in iCalendar.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum End {
    /// The last day an occurrence may start on.
    Until(Date),
    /// After this many occurrences, counted from the first:
    /// `1..=MAX_REPEAT_COUNT`.
    Count(u16),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Every {
    Day,
    /// On these weekdays, or the start's own. Weeks begin on Monday.
    Week(Option<Weekdays>),
    /// On this weekday of the month, or the start's date (a month
    /// without that date is skipped).
    Month(Option<NthWeekday>),
    /// On this weekday of the month given (1 to 12), or the start's
    /// date and month.
    Year(Option<(u8, NthWeekday)>),
}

/// A set of weekdays, never empty.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Weekdays(u8);

impl Weekdays {
    pub const MONDAY_TO_FRIDAY: Self = Self(0b001_1111);

    /// From weekdays counted from Monday (0). `None` when there are
    /// none, or one is past Sunday (6).
    pub fn new(days: impl IntoIterator<Item = u8>) -> Option<Self> {
        let mut set = 0;
        for day in days {
            if day > 6 {
                return None;
            }
            set |= 1 << day;
        }
        (set != 0).then_some(Self(set))
    }

    /// The weekdays, from Monday (0) on.
    pub fn iter(self) -> impl Iterator<Item = u8> {
        (0..7).filter(move |day| self.0 & (1 << day) != 0)
    }
}

/// The first to fourth, or the last, of a weekday in a month.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct NthWeekday {
    /// 1 to 4, or -1 for the last.
    pub nth: i8,
    /// From Monday (0).
    pub weekday: u8,
}

impl NthWeekday {
    fn parse(text: &str) -> Option<Self> {
        let (nth, code) = text.split_at_checked(text.len().checked_sub(2)?)?;
        let nth = nth.parse().ok()?;
        matches!(nth, -1 | 1..=4).then_some(())?;
        Some(Self {
            nth,
            weekday: weekday_of(code)?,
        })
    }

    fn rule(self) -> String {
        format!("{}{}", self.nth, WEEKDAY_CODES[usize::from(self.weekday)])
    }
}

fn weekday_of(code: &str) -> Option<u8> {
    let at = WEEKDAY_CODES.iter().position(|c| *c == code)?;
    u8::try_from(at).ok()
}

/// `YYYYMMDD`.
fn parse_date(text: &str) -> Option<Date> {
    if text.len() != 8 || !text.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    Date::new(
        text[..4].parse().ok()?,
        text[4..6].parse().ok()?,
        text[6..].parse().ok()?,
    )
    .ok()
}

impl Repeat {
    // The basic rules every client's menu offers.
    pub const DAILY: Self = Self::every(Every::Day);
    /// Monday to Friday.
    pub const WEEKDAYS: Self = Self::every(Every::Week(Some(Weekdays::MONDAY_TO_FRIDAY)));
    pub const WEEKLY: Self = Self::every(Every::Week(None));
    pub const MONTHLY: Self = Self::every(Every::Month(None));

    /// Every one of them, with no end.
    pub const fn every(every: Every) -> Self {
        Self {
            every,
            interval: 1,
            end: None,
        }
    }

    /// The rule names its weekdays rather than reading its day off the
    /// `when`, so moving an occurrence to another day does not move it.
    pub fn names_weekdays(self) -> bool {
        matches!(
            self.every,
            Every::Week(Some(_)) | Every::Month(Some(_)) | Every::Year(Some(_))
        )
    }

    /// The `RRULE` body the rule is stored as: one spelling per rule.
    pub fn rule(self) -> String {
        let mut out = String::from(match self.every {
            Every::Day => "FREQ=DAILY",
            Every::Week(_) => "FREQ=WEEKLY",
            Every::Month(_) => "FREQ=MONTHLY",
            Every::Year(_) => "FREQ=YEARLY",
        });
        if self.interval != 1 {
            out += &format!(";INTERVAL={}", self.interval);
        }
        match self.every {
            Every::Week(Some(days)) => {
                let codes: Vec<_> = days.iter().map(|d| WEEKDAY_CODES[usize::from(d)]).collect();
                out += &format!(";BYDAY={}", codes.join(","));
            }
            Every::Month(Some(on)) => out += &format!(";BYDAY={}", on.rule()),
            Every::Year(Some((month, on))) => {
                out += &format!(";BYMONTH={month};BYDAY={}", on.rule());
            }
            Every::Day | Every::Week(None) | Every::Month(None) | Every::Year(None) => {}
        }
        match self.end {
            Some(End::Until(d)) => {
                out += &format!(";UNTIL={:04}{:02}{:02}", d.year(), d.month(), d.day());
            }
            Some(End::Count(n)) => out += &format!(";COUNT={n}"),
            None => {}
        }
        out
    }

    /// The rule a stored string names; `None` for one this build does
    /// not know, another spelling of a known one included.
    pub fn parse(rule: &str) -> Option<Self> {
        let (mut freq, mut interval, mut end) = (None, 1, None);
        let (mut by_day, mut by_month) = (None, None);
        for part in rule.split(';') {
            let (key, value) = part.split_once('=')?;
            match key {
                "FREQ" => freq = Some(value),
                "INTERVAL" => interval = value.parse().ok()?,
                "BYDAY" => by_day = Some(value),
                "BYMONTH" => by_month = Some(value.parse::<u8>().ok()?),
                "UNTIL" => end = Some(End::Until(parse_date(value)?)),
                "COUNT" => end = Some(End::Count(value.parse().ok()?)),
                _ => return None,
            }
        }
        if !(1..=MAX_REPEAT_INTERVAL).contains(&interval)
            || by_month.is_some_and(|m| !(1..=12).contains(&m))
            || matches!(end, Some(End::Count(n)) if !(1..=MAX_REPEAT_COUNT).contains(&n))
        {
            return None;
        }
        let every = match (freq?, by_day, by_month) {
            ("DAILY", None, None) => Every::Day,
            ("WEEKLY", None, None) => Every::Week(None),
            ("WEEKLY", Some(days), None) => {
                let days: Option<Vec<u8>> = days.split(',').map(weekday_of).collect();
                Every::Week(Some(Weekdays::new(days?)?))
            }
            ("MONTHLY", None, None) => Every::Month(None),
            ("MONTHLY", Some(on), None) => Every::Month(Some(NthWeekday::parse(on)?)),
            ("YEARLY", None, None) => Every::Year(None),
            ("YEARLY", Some(on), Some(month)) => Every::Year(Some((month, NthWeekday::parse(on)?))),
            _ => return None,
        };
        let parsed = Self {
            every,
            interval,
            end,
        };
        // One spelling, so that the register compares as the rule does.
        (parsed.rule() == rule).then_some(parsed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rules_read_back_as_they_are_written() {
        for rule in [
            "FREQ=DAILY",
            "FREQ=DAILY;INTERVAL=3;UNTIL=20270630",
            "FREQ=WEEKLY",
            "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR",
            "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,SU",
            "FREQ=MONTHLY;INTERVAL=99",
            "FREQ=MONTHLY;BYDAY=2TU",
            "FREQ=MONTHLY;BYDAY=-1FR;UNTIL=20280229",
            "FREQ=YEARLY",
            "FREQ=YEARLY;INTERVAL=2;BYMONTH=11;BYDAY=4TH",
            "FREQ=DAILY;COUNT=1",
            "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,SU;COUNT=999",
        ] {
            assert_eq!(Repeat::parse(rule).map(Repeat::rule).as_deref(), Some(rule));
        }
        assert_eq!(
            Repeat::parse("FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR"),
            Some(Repeat::WEEKDAYS)
        );
    }

    #[test]
    fn other_rules_are_not_known() {
        for rule in [
            "",
            "FREQ=HOURLY",
            "FREQ=DAILY;COUNT=0",
            "FREQ=DAILY;COUNT=03",
            "FREQ=DAILY;COUNT=1000",
            "FREQ=DAILY;COUNT=3;INTERVAL=2",
            "FREQ=DAILY;COUNT=3;UNTIL=20270630",
            "FREQ=DAILY;UNTIL=20270630;COUNT=3",
            "FREQ=DAILY;INTERVAL=1",
            "FREQ=DAILY;INTERVAL=0",
            "FREQ=DAILY;INTERVAL=100",
            "FREQ=DAILY;BYDAY=MO",
            "FREQ=WEEKLY;BYDAY=",
            "FREQ=WEEKLY;BYDAY=TU,MO",
            "FREQ=WEEKLY;BYDAY=2MO",
            "FREQ=MONTHLY;BYDAY=MO",
            "FREQ=MONTHLY;BYDAY=5MO",
            "FREQ=MONTHLY;BYDAY=é",
            "FREQ=YEARLY;BYDAY=2TU",
            "FREQ=YEARLY;BYMONTH=13;BYDAY=2TU",
            "FREQ=DAILY;UNTIL=20270230",
            "FREQ=DAILY;UNTIL=20270630T000000Z",
        ] {
            assert_eq!(Repeat::parse(rule), None, "{rule}");
        }
    }
}
