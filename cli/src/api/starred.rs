//! Starred: the curated Focus lens (`spec/focus.md`; "Starred" is the
//! UI's name for it). Starring and unstarring an item are
//! `items::star` / `items::unstar`.

use std::collections::HashMap;

use monoplan_core::{Doc, DocId, ItemView};
use serde::Serialize;
use uuid::Uuid;

use super::{
    Ctx, doc_tag,
    items::{ItemState, Place},
    lists::ListNames,
};
use crate::workspace::Candidate;

/// One starred item; the `starred --json` row.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct StarredItem {
    /// 1-based position among the rows returned.
    pub pos: u32,
    pub id: String,
    pub text: String,
    pub list_id: String,
    pub state: ItemState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub place: Option<Place>,
    /// The full lens only: the row's workspace (`doc_name` absent for
    /// Home and an unnamed doc) and its list's name there.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub doc_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub doc_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub list_name: Option<String>,
}

fn row(
    pos: usize,
    item: &ItemView,
    tag: Option<&Candidate>,
    list_name: Option<String>,
) -> StarredItem {
    let (doc_id, doc_name) = doc_tag(tag);
    StarredItem {
        pos: pos as u32,
        id: item.id.clone(),
        text: item.text.clone(),
        list_id: item.list_id.clone(),
        state: item.state.into(),
        place: item.place.as_ref().map(Place::from),
        doc_id,
        doc_name,
        list_name,
    }
}

/// The workspace's own lens: its Open referenced items in curated
/// order. Entries that point into another workspace are not resolved
/// here; [`starred_everywhere`] is the full lens.
pub fn starred(cx: &Ctx) -> anyhow::Result<Vec<StarredItem>> {
    Ok(cx
        .doc
        .focus_view()
        .iter()
        .enumerate()
        .map(|(i, item)| row(i + 1, item, None, None))
        .collect())
}

/// One resolved row of the full lens: its workspace, the item, and
/// its list's name in that workspace (`None` when the list is gone).
pub struct StarredRow<'a> {
    pub doc: &'a Candidate,
    pub item: ItemView,
    pub list_name: Option<String>,
}

/// The full lens over `docs`, every workspace the caller has open,
/// `primary` being Home. Home's entries in curated order; a foreign
/// entry resolves in the doc it names and is skipped when that doc is
/// not open (not synced yet, or left) or the item is missing; any
/// entry is skipped when its item is not Open. The core already dedups
/// by item id.
pub fn resolve_all<'a>(
    docs: &'a [(Candidate, &'a Doc)],
    primary: DocId,
) -> anyhow::Result<Vec<StarredRow<'a>>> {
    let by_id: HashMap<DocId, &'a (Candidate, &'a Doc)> =
        docs.iter().map(|e| (e.0.doc_id, e)).collect();
    let (home_tag, home) = by_id
        .get(&primary)
        .map(|(c, d)| (c, *d))
        .ok_or_else(|| anyhow::anyhow!("the Home workspace is not open"))?;
    let mut list_names: HashMap<DocId, ListNames> = HashMap::new();
    let mut rows = Vec::new();
    for entry in home.focus_entries() {
        let (tag, doc) = match &entry.doc_id {
            None => (home_tag, home),
            Some(id) => match Uuid::parse_str(id).ok().and_then(|u| by_id.get(&DocId(u))) {
                Some((c, d)) => (c, *d),
                None => continue,
            },
        };
        let Some(item) = doc.get_item(&entry.item_id) else {
            continue;
        };
        if !item.is_open() {
            continue;
        }
        let list_name = list_names
            .entry(tag.doc_id)
            .or_insert_with(|| ListNames::of(doc))
            .of_item(&item);
        rows.push(StarredRow {
            doc: tag,
            item,
            list_name,
        });
    }
    Ok(rows)
}

/// The full lens: Home's entries in curated order with each
/// cross-workspace entry resolved against the doc it names
/// ([`resolve_all`]), every row tagged with its
/// workspace and list. Entries whose doc is not open or whose item is
/// missing or not Open are left out. Reads only; pruning dead refs
/// stays with the clients that observe the close.
pub fn starred_everywhere(cx: &Ctx) -> anyhow::Result<Vec<StarredItem>> {
    let home = cx
        .home
        .ok_or_else(|| anyhow::anyhow!("the Home workspace is not open"))?;
    Ok(resolve_all(cx.workspaces, home)?
        .iter()
        .enumerate()
        .map(|(i, r)| row(i + 1, &r.item, Some(r.doc), r.list_name.clone()))
        .collect())
}

/// Reorder a starred item: to directly under `after`, another starred
/// item, or else to the 1-based `pos` (the top when neither is given).
///
/// A position counts every live entry, the ones a client cannot show
/// included (a ref into a workspace that is not open, or to an item
/// that has closed there), so a client that shows the resolved lens
/// names a neighbour with `after` instead: the item lands directly
/// under it, whatever hidden entries sit around them.
pub fn move_starred(
    cx: &Ctx,
    id: &str,
    pos: Option<usize>,
    after: Option<&str>,
) -> anyhow::Result<()> {
    let index = match after {
        Some(anchor) => {
            let entries = cx.doc.focus_entries();
            let at = |id: &str| entries.iter().position(|e| e.item_id == id);
            let Some(anchor_at) = at(anchor) else {
                anyhow::bail!("not starred: {anchor}");
            };
            match at(id) {
                // The slot the item ends up in: taking it out from
                // above the anchor moves the anchor up one.
                Some(from) if from < anchor_at => anchor_at,
                _ => anchor_at + 1,
            }
        }
        None => pos.unwrap_or(1).saturating_sub(1),
    };
    cx.doc.move_in_focus(id, index)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use monoplan_core::{ItemLifecycle, LIST_INBOX};

    #[test]
    fn full_lens_resolves_foreign_refs_in_home_order_and_skips_the_rest() {
        let home = Doc::new().unwrap();
        let work = Doc::new().unwrap();
        work.set_doc_name(Some("Work")).unwrap();
        let home_id = DocId(Uuid::from_u128(1));
        let work_id = DocId(Uuid::from_u128(2));
        let gone_id = DocId(Uuid::from_u128(3));

        let h = home.add_item(LIST_INBOX, "home item").unwrap();
        let w = work.add_item(LIST_INBOX, "work item").unwrap();
        let w_done = work.add_item(LIST_INBOX, "work done").unwrap();
        work.set_item_lifecycle(&w_done, ItemLifecycle::Done)
            .unwrap();
        // Curated order: Work's first, then Home's own, then a ref into
        // a doc this install does not hold and one to a closed item.
        home.add_foreign_to_focus(&work_id.0.to_string(), &w, usize::MAX)
            .unwrap();
        home.add_to_focus(&h, usize::MAX).unwrap();
        home.add_foreign_to_focus(
            &gone_id.0.to_string(),
            "01000000000000000000000000000000",
            usize::MAX,
        )
        .unwrap();
        home.add_foreign_to_focus(&work_id.0.to_string(), &w_done, usize::MAX)
            .unwrap();

        let docs = [
            (
                Candidate {
                    doc_id: home_id,
                    name: None,
                },
                &home,
            ),
            (
                Candidate {
                    doc_id: work_id,
                    name: Some("Work".into()),
                },
                &work,
            ),
        ];
        let rows = resolve_all(&docs, home_id).unwrap();
        let got: Vec<(&str, Option<&str>, Option<&str>)> = rows
            .iter()
            .map(|r| {
                (
                    r.item.text.as_str(),
                    r.doc.name.as_deref(),
                    r.list_name.as_deref(),
                )
            })
            .collect();
        assert_eq!(
            got,
            vec![
                ("work item", Some("Work"), Some("Inbox")),
                ("home item", None, Some("Inbox")),
            ]
        );
        // The single-doc view stays local: Home's own item only.
        assert_eq!(home.focus_view().len(), 1);
    }
}
