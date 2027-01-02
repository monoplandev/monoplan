//! `monoplan agenda`: dated items by day, Today first, then the coming
//! days (`spec/calendar-plan.md` "Agenda"). An Open task whose `when`
//! has passed is still to do and folds into Today as overdue; an
//! event's past `when` has gone by and places nothing.
//! A done task is off the agenda (`spec/calendar-plan.md` "Completed
//! today"). A done event keeps its `when` day and slot (it happened
//! then, whatever was ticked). Events (`spec/events-plan.md`) otherwise place and
//! print by the same rules; an event always has a `when`, so it always
//! has a day.
//!
//! Placement, tone, and ordering are `api::agenda_rules`.
//!
//! `--all` merges every workspace this install can open into one
//! agenda (the daemon runs it over its open docs, `spec/cli.md`
//! §Agenda): the same placement over every doc's items at once, each
//! row tagged with its workspace, and the Home doc's
//! `calendar_hidden_docs` left out as on the web calendar.

use std::io::Write;

use chrono::{Datelike, NaiveDate};
use clap::Parser;
use serde::{Deserialize, Serialize};

use super::items::{date_tags, row_box, shown_text, write_json};
use monoplan_api::workspace::{Candidate, HOME_LABEL};
use monoplan_api::{
    self as api, Ctx,
    agenda::{AgendaQuery, AgendaTone as Tone},
    agenda_rules::AgendaDay,
};

#[derive(Parser, Debug, Clone, Serialize, Deserialize)]
pub struct AgendaArgs {
    /// How many days past today to show (Today is always shown).
    #[arg(long, default_value_t = 14)]
    pub days: u32,
    /// How many days before today to show: the days that have gone by
    /// (the events that happened on them). 0, the default, shows none.
    #[arg(long, default_value_t = 0)]
    #[serde(default, skip_serializing_if = "is_zero")]
    pub past: u32,
    /// Override the local date used as "today" (`YYYY-MM-DD`).
    #[arg(long)]
    pub today: Option<String>,
    /// Machine-parseable output.
    #[arg(long)]
    pub json: bool,
    /// Every workspace this install can open, merged; rows carry their
    /// workspace. Takes no `-w`. Workspaces hidden from the calendar
    /// (the Home doc's `calendar_hidden_docs`) are left out.
    #[arg(long)]
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub all: bool,
}

/// Keeps `past` off the wire when unset, as `all` is.
fn is_zero(n: &u32) -> bool {
    *n == 0
}

fn tone_label(tone: Tone) -> Option<&'static str> {
    match tone {
        Tone::Neutral => None,
        Tone::Overdue => Some("overdue"),
    }
}

/// `agenda`, and with `--all` one agenda over every workspace the
/// install has open (`api::agenda::place`). Rows of the merged one
/// carry their workspace.
pub fn run(cx: &Ctx, args: AgendaArgs, out: &mut dyn Write) -> anyhow::Result<()> {
    let placed = api::agenda::place(
        cx,
        &AgendaQuery {
            days: args.days,
            past_days: args.past,
            today: args.today.as_deref(),
            everywhere: args.all,
            spread: false,
            repeats_to: None,
        },
    )?;
    if args.json {
        write_json(out, &api::agenda::groups(&placed))
    } else {
        print_agenda(out, &placed.days, &placed.today)
    }
}

/// `  [Work]` after a merged row, `  [Personal]` for Home; nothing on
/// a single-doc agenda.
fn doc_tag(doc: Option<&Candidate>) -> String {
    doc.map(|c| format!("  [{}]", c.name.as_deref().unwrap_or(HOME_LABEL)))
        .unwrap_or_default()
}

fn print_agenda(out: &mut dyn Write, days: &[AgendaDay], today: &str) -> anyhow::Result<()> {
    for (i, day) in days.iter().enumerate() {
        if i > 0 {
            writeln!(out)?;
        }
        let weekday = NaiveDate::parse_from_str(&day.day, "%Y-%m-%d")
            .map(|d| d.weekday().to_string())
            .unwrap_or_default();
        if day.day == today {
            writeln!(out, "Today  {}  {weekday}", day.day)?;
        } else {
            writeln!(out, "{}  {weekday}", day.day)?;
        }
        if day.rows.is_empty() {
            writeln!(out, "  (nothing)")?;
        }
        for row in &day.rows {
            let tone = tone_label(row.tone)
                .map(|l| format!("  ({l})"))
                .unwrap_or_default();
            writeln!(
                out,
                "  {}  {} {}{}{}{tone}",
                row.item.id,
                row_box(&row.item),
                shown_text(&row.item.text),
                date_tags(&row.item),
                doc_tag(row.doc.as_ref())
            )?;
        }
    }
    Ok(())
}
