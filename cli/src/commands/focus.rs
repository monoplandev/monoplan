//! Starred commands: `starred` (list, `mv` to reorder).
//!
//! The curated single-tier Focus lens (`spec/focus.md`), surfaced to the
//! user as "Starred" (the spec's naming note). References items across
//! lists; the referenced item stays in its home list. `monoplan starred`
//! lists the view; `item set --star [POS]` / `--unstar` (in `items`)
//! and `starred mv` mutate the reference container. `monoplan focus
//! [add|rm|mv]` is the hidden pre-rename spelling: `focus` aliases
//! `starred`, and `add` / `rm` stay as hidden sub-subcommands. The IPC
//! frame is still `DocCmd::Focus(FocusArgs)`.
//!
//! Positions on the CLI are **1-based** to match the numbered listing a
//! user sees from `monoplan starred`; they are converted to the doc
//! layer's 0-based visible index here.
//!
//! `starred --all` is the host's half of `spec/focus.md` "Foreign refs":
//! the Home doc's full entry list with each foreign ref resolved against
//! the doc it names, non-Open and unresolvable entries left out, every
//! row tagged with its workspace and list. The daemon runs it over its
//! open docs; it is what the iOS Starred tab reads. Pruning dead foreign
//! refs stays with the clients that observe the close (the web does);
//! this read never writes.

use std::io::Write;

use clap::{Parser, Subcommand};
use monoplan_core::Doc;
use serde::{Deserialize, Serialize};

use super::items::write_json;
use monoplan_api::workspace::HOME_LABEL;
use monoplan_api::{self as api, Ctx, starred::StarredItem};

#[derive(Parser, Debug, Clone, Serialize, Deserialize)]
pub struct FocusArgs {
    #[command(subcommand)]
    pub cmd: Option<FocusCmd>,
    /// Machine-parseable output for the list view.
    #[arg(long, global = true)]
    pub json: bool,
    /// The full lens: starred items in every workspace this install can
    /// open (Starred is personal, so this is Home's list with its
    /// cross-workspace entries resolved). Lists only; takes no `-w`.
    #[arg(long)]
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub all: bool,
}

#[derive(Subcommand, Debug, Clone, Serialize, Deserialize)]
pub enum FocusCmd {
    /// Hidden pre-rename spelling of `item set --star`. No-op if the item is
    /// already starred or is not Open (Done / binned items cannot be
    /// starred).
    #[command(hide = true)]
    Add {
        item_id: String,
        /// 1-based position to insert at (default: the top).
        pos: Option<usize>,
    },
    /// Hidden pre-rename spelling of `item set --unstar`.
    #[command(hide = true)]
    Rm { item_id: String },
    /// Reorder a starred item: to a 1-based position, or directly after another starred item.
    Mv {
        item_id: String,
        #[arg(required_unless_present = "after")]
        pos: Option<usize>,
        /// Put it directly after this starred item instead of at a position.
        #[arg(long, value_name = "ITEM_ID", conflicts_with = "pos")]
        #[serde(default)]
        after: Option<String>,
    },
}

/// `starred`, and with `--all` the full lens (`api::starred`); `mv`
/// and the hidden `add` / `rm` write the command's own doc.
pub fn run(cx: &Ctx, args: FocusArgs, out: &mut dyn Write) -> anyhow::Result<()> {
    let doc = cx.doc;
    match args.cmd {
        None if args.all => show(&api::starred::starred_everywhere(cx)?, args.json, out),
        None => show(&api::starred::starred(cx)?, args.json, out),
        Some(_) if args.all => anyhow::bail!("starred --all only lists; mv takes -w instead"),
        Some(FocusCmd::Add { item_id, pos }) => add(doc, &item_id, pos, out),
        Some(FocusCmd::Rm { item_id }) => rm(doc, &item_id, out),
        Some(FocusCmd::Mv {
            item_id,
            pos,
            after,
        }) => {
            api::starred::move_starred(cx, &item_id, pos, after.as_deref())?;
            writeln!(out, "{item_id}")?;
            Ok(())
        }
    }
}

/// The numbered listing; rows of the full lens end in their
/// workspace.
fn show(rows: &[StarredItem], json: bool, out: &mut dyn Write) -> anyhow::Result<()> {
    if json {
        return write_json(out, &rows);
    }
    for r in rows {
        // The position matches the `--star` / `starred mv` argument
        // space. Starred is Open-only, so the box carries the workflow
        // state mark.
        let mark = super::items::state_mark(r.state.into());
        write!(
            out,
            "{:>3}  {}  [{mark}] {}",
            r.pos,
            r.id,
            super::items::shown_text(&r.text)
        )?;
        if r.doc_id.is_some() {
            write!(out, "  [{}]", r.doc_name.as_deref().unwrap_or(HOME_LABEL))?;
        }
        writeln!(out)?;
    }
    Ok(())
}

fn add(doc: &Doc, item_id: &str, pos: Option<usize>, out: &mut dyn Write) -> anyhow::Result<()> {
    // Absent position is the top; a 1-based position converts to the
    // 0-based visible index the doc layer expects.
    let index = pos.map(one_based_to_index).unwrap_or(0);
    doc.add_to_focus(item_id, index)?;
    writeln!(out, "{item_id}")?;
    Ok(())
}

fn rm(doc: &Doc, item_id: &str, out: &mut dyn Write) -> anyhow::Result<()> {
    doc.remove_from_focus(item_id)?;
    writeln!(out, "{item_id}")?;
    Ok(())
}

/// Map a user-facing 1-based position to the 0-based visible index. A `0`
/// (or the absurd) clamps to the first slot; the doc layer clamps the top.
pub fn one_based_to_index(pos: usize) -> usize {
    pos.saturating_sub(1)
}

#[cfg(test)]
mod tests {
    use super::*;
    use monoplan_api::Lens;
    use monoplan_core::LIST_INBOX;
    use uuid::Uuid;

    /// A drag on the Starred page (`Engine::move_starred`, `starred mv
    /// --after`): `after` lands the item directly under its neighbour
    /// even with an entry between them the page cannot show.
    #[test]
    fn mv_reorders_past_hidden_entries() {
        let home = Doc::new().unwrap();
        let ids: Vec<String> = ["a", "b", "c"]
            .iter()
            .map(|t| {
                let id = home.add_item(LIST_INBOX, t).unwrap();
                home.add_to_focus(&id, usize::MAX).unwrap();
                id
            })
            .collect();
        // A ref into a doc that is not open, between a and b.
        let hidden = "01000000000000000000000000000000";
        home.add_foreign_to_focus(&Uuid::from_u128(9).to_string(), hidden, 1)
            .unwrap();
        let order = || -> Vec<String> {
            home.focus_entries()
                .into_iter()
                .map(|e| match home.get_item(&e.item_id) {
                    Some(item) => item.text,
                    None => "hidden".into(),
                })
                .collect()
        };
        assert_eq!(order(), ["a", "hidden", "b", "c"]);
        let mv = |item: &str, pos: Option<usize>, after: Option<&str>| {
            api::starred::move_starred(
                &Ctx::bare(&home, &[&home], &Lens::home(&home)),
                item,
                pos,
                after,
            )
        };
        // Down: a under b.
        mv(&ids[0], None, Some(&ids[1])).unwrap();
        assert_eq!(order(), ["hidden", "b", "a", "c"]);
        // Up: c under b.
        mv(&ids[2], None, Some(&ids[1])).unwrap();
        assert_eq!(order(), ["hidden", "b", "c", "a"]);
        // To the top: a position, above the hidden entry too.
        mv(&ids[0], Some(1), None).unwrap();
        assert_eq!(order(), ["a", "hidden", "b", "c"]);
        // Under the last row.
        mv(&ids[0], None, Some(&ids[2])).unwrap();
        assert_eq!(order(), ["hidden", "b", "c", "a"]);
        assert!(mv(&ids[0], None, Some("nope")).is_err());
    }
}
