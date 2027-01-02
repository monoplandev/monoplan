//! Items: the rows of a list, one item's page, adding, and every
//! per-item write. Each setter is its own core setter and its own
//! commit.

use monoplan_core::{
    ItemLifecycle, ItemView, PlaceSuggestion, Repeat, WorkflowState, fold_label, place_suggestions,
};
use serde::Serialize;

use super::Ctx;

/// The workflow register's state (`spec/data-model.md` "Lifecycle").
/// Serialises as the canonical name (`WorkflowState::name`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum ItemState {
    Backlog,
    Todo,
    InProgress,
    Review,
    Done,
    Cancelled,
}

impl From<WorkflowState> for ItemState {
    fn from(s: WorkflowState) -> Self {
        match s {
            WorkflowState::Backlog => ItemState::Backlog,
            WorkflowState::Todo => ItemState::Todo,
            WorkflowState::InProgress => ItemState::InProgress,
            WorkflowState::Review => ItemState::Review,
            WorkflowState::Done => ItemState::Done,
            WorkflowState::Cancelled => ItemState::Cancelled,
        }
    }
}

impl From<ItemState> for WorkflowState {
    fn from(s: ItemState) -> Self {
        match s {
            ItemState::Backlog => WorkflowState::Backlog,
            ItemState::Todo => WorkflowState::Todo,
            ItemState::InProgress => WorkflowState::InProgress,
            ItemState::Review => WorkflowState::Review,
            ItemState::Done => WorkflowState::Done,
            ItemState::Cancelled => WorkflowState::Cancelled,
        }
    }
}

impl From<ItemState> for ItemLifecycle {
    fn from(s: ItemState) -> Self {
        match s {
            ItemState::Backlog => ItemLifecycle::Backlog,
            ItemState::Todo => ItemLifecycle::Todo,
            ItemState::InProgress => ItemLifecycle::InProgress,
            ItemState::Review => ItemLifecycle::Review,
            ItemState::Done => ItemLifecycle::Done,
            ItemState::Cancelled => ItemLifecycle::Cancelled,
        }
    }
}

/// How an event repeats (`monoplan_core::Repeat`, `spec/events-plan.md`
/// "Repeating events"). Weekly and monthly take their weekday and date
/// from the item's `when`. Serialises as the stored `RRULE` body.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(into = "String")]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum RepeatRule {
    Daily,
    /// Monday to Friday.
    Weekdays,
    Weekly,
    /// A month without the date is skipped.
    Monthly,
    /// Any other rule, as its `RRULE` body.
    Custom {
        rule: String,
    },
}

impl From<Repeat> for RepeatRule {
    fn from(r: Repeat) -> Self {
        match r {
            Repeat::DAILY => RepeatRule::Daily,
            Repeat::WEEKDAYS => RepeatRule::Weekdays,
            Repeat::WEEKLY => RepeatRule::Weekly,
            Repeat::MONTHLY => RepeatRule::Monthly,
            r => RepeatRule::Custom { rule: r.rule() },
        }
    }
}

impl From<RepeatRule> for String {
    fn from(r: RepeatRule) -> Self {
        match r {
            RepeatRule::Daily => Repeat::DAILY.rule(),
            RepeatRule::Weekdays => Repeat::WEEKDAYS.rule(),
            RepeatRule::Weekly => Repeat::WEEKLY.rule(),
            RepeatRule::Monthly => Repeat::MONTHLY.rule(),
            RepeatRule::Custom { rule } => rule,
        }
    }
}

/// An item's place (`monoplan_core::Place`, `spec/place-plan.md`),
/// copied at this boundary so the core stays free of uniffi. Serialises
/// exactly as the core type does.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Place {
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lat: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lon: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub address: Option<String>,
    /// Opaque provider hint (`osm:node/123`).
    #[serde(skip_serializing_if = "Option::is_none", rename = "ref")]
    pub reference: Option<String>,
}

impl From<&monoplan_core::Place> for Place {
    fn from(p: &monoplan_core::Place) -> Self {
        Place {
            label: p.label.clone(),
            lat: p.lat,
            lon: p.lon,
            address: p.address.clone(),
            reference: p.reference.clone(),
        }
    }
}

impl From<Place> for monoplan_core::Place {
    fn from(p: Place) -> Self {
        monoplan_core::Place {
            label: p.label,
            lat: p.lat,
            lon: p.lon,
            address: p.address,
            reference: p.reference,
        }
    }
}

/// One attachment of an item (`monoplan_core::ItemFile`,
/// `spec/attachments.md`), copied at this boundary like [`Place`]: what
/// the doc says of it. The bytes are the server's, fetched when the
/// file is opened (`monoplan_engine::files`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct ItemFile {
    pub id: String,
    /// As the attaching client wrote it: shown, never trusted as a
    /// path.
    pub name: String,
    /// Media type as that client saw it; empty when unknown.
    pub mime: String,
    /// Plaintext bytes.
    pub size: u64,
    /// Unix millis.
    pub created_at: i64,
    /// An image's size in pixels, both or neither.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
}

impl From<&monoplan_core::ItemFile> for ItemFile {
    fn from(f: &monoplan_core::ItemFile) -> Self {
        ItemFile {
            id: f.id.clone(),
            name: f.name.clone(),
            mime: f.mime.clone(),
            size: f.size,
            created_at: f.created_at,
            width: f.width,
            height: f.height,
        }
    }
}

/// One item as a list shows it; the `item ls --json` row.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Item {
    pub id: String,
    pub text: String,
    pub list_id: String,
    /// The workflow register's state, whatever the bin mask says:
    /// `binned_at` tells a binned item.
    pub state: ItemState,
    /// Unix millis the register's state was entered.
    pub lifecycle_at: i64,
    pub created_at: i64,
    /// Creator's account id, when the creating client stamped one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub created_by: Option<String>,
    /// Account id of the member the item is assigned to, when it is
    /// (`spec/sharing-plan.md` "Assignment").
    #[serde(skip_serializing_if = "Option::is_none")]
    pub assignee: Option<String>,
    pub started_at: Option<i64>,
    pub done_at: Option<i64>,
    pub binned_at: Option<i64>,
    /// Planned date (`YYYY-MM-DD` or `YYYY-MM-DDTHH:MM`), when set:
    /// wall time on this device, whether or not it is fixed to a zone.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub when: Option<String>,
    /// The IANA zone the `when` is fixed to (`spec/calendar-plan.md`
    /// "Fixed instants"); absent when it is floating.
    #[serde(skip_serializing_if = "Option::is_none")]
    #[cfg_attr(feature = "uniffi", uniffi(default = None))]
    pub when_zone: Option<String>,
    /// Pending date suggestion (`when`-shaped), when one is unanswered.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub when_suggested: Option<String>,
    /// An event (`spec/events-plan.md`): flagged and dated. Its date
    /// goes by instead of going overdue.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub event: bool,
    /// How the event repeats, when it does; `when` is then its first
    /// occurrence's.
    #[serde(rename = "repeat", skip_serializing_if = "Option::is_none")]
    #[cfg_attr(feature = "uniffi", uniffi(default = None))]
    pub repeats: Option<RepeatRule>,
    /// On a repeating event, the `when` of its next occurrence, today's
    /// included: the date a row shows. Worked out as the row is read,
    /// so not on the JSON.
    #[serde(skip)]
    #[cfg_attr(feature = "uniffi", uniffi(default = None))]
    pub next_when: Option<String>,
    /// Duration in whole minutes, when set.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration: Option<u32>,
    /// Place (`{label, lat?, lon?, address?, ref?}`), when set.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub place: Option<Place>,
}

impl From<&ItemView> for Item {
    fn from(item: &ItemView) -> Self {
        Item {
            id: item.id.clone(),
            text: item.text.clone(),
            list_id: item.list_id.clone(),
            state: item.state.into(),
            lifecycle_at: item.lifecycle_at,
            created_at: item.created_at,
            created_by: item.created_by.clone(),
            assignee: item.assignee.clone(),
            started_at: item.started_at,
            done_at: item.done_at,
            binned_at: item.binned_at,
            when: item.when.clone(),
            when_zone: item.when_zone().map(str::to_string),
            when_suggested: item.when_suggested.clone(),
            event: item.event,
            repeats: item.repeat.map(RepeatRule::from),
            next_when: crate::repeat::next_when(item),
            duration: item.duration,
            place: item.place.as_ref().map(Place::from),
        }
    }
}

/// The items of `list` in order, binned ones left out; closed ones
/// (`Done`, `Cancelled`) only with `include_done`. Inbox leaves its
/// dated items out too: the agenda shows those. The core views, for
/// a caller that renders more than the row carries; [`items`] is the
/// rows.
pub fn item_views(cx: &Ctx, list: &str, include_done: bool) -> Vec<ItemView> {
    if !include_done {
        // The Open projection alone: the list's closed history is not
        // read.
        return cx.doc.open_items_in_list(list);
    }
    let mut items = cx.doc.items_in_list(list, false);
    items.retain(|i| i.is_listed() || i.is_closed());
    items
}

/// [`item_views`] as rows.
pub fn items(cx: &Ctx, list: &str, include_done: bool) -> anyhow::Result<Vec<Item>> {
    Ok(item_views(cx, list, include_done)
        .iter()
        .map(Item::from)
        .collect())
}

/// Add one item per text to `list` and return their ids, in the order
/// given. `top` puts them above the list's open items (one commit);
/// otherwise each is appended.
pub fn add_items(cx: &Ctx, list: &str, texts: &[String], top: bool) -> anyhow::Result<Vec<String>> {
    if texts.is_empty() {
        anyhow::bail!("no item text provided");
    }
    // The core takes an empty text as an untitled item; `add` names
    // what it makes. A capture may be untitled (`capture`).
    if texts.iter().any(|t| t.trim().is_empty()) {
        anyhow::bail!("item text is empty");
    }
    if top {
        let texts: Vec<&str> = texts.iter().map(String::as_str).collect();
        return Ok(cx.doc.add_items_at(list, &texts, 0)?);
    }
    let mut ids = Vec::with_capacity(texts.len());
    for text in texts {
        ids.push(cx.doc.add_item(list, text)?);
    }
    Ok(ids)
}

/// What a capture sets on the item it creates besides its title: the
/// fields picked on the capture surface before the item existed.
#[derive(Debug, Clone, Default, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct NewItemFields {
    /// Planned date (`YYYY-MM-DD` or `YYYY-MM-DDTHH:MM`).
    pub when: Option<String>,
    /// Duration in whole minutes; only with `when`.
    pub duration: Option<u32>,
    /// An event (`spec/events-plan.md`); only with `when`.
    pub event: bool,
    pub place: Option<Place>,
    /// As [`set_place`]'s `exact`.
    pub place_exact: bool,
    /// The date the title names, raised as the item's suggestion; only
    /// without `when` (a date set answers it).
    pub when_suggested: Option<String>,
    /// The open state the item is made in: a board lane's own add
    /// (`spec/board.md` "Capture"). `None` is Backlog, as any add.
    #[cfg_attr(feature = "uniffi", uniffi(default = None))]
    pub state: Option<ItemState>,
    /// Straight above this open item of the list, over `top`: where a
    /// list's or a board lane's draft is (`spec/board.md` "Capture"),
    /// each item of a run typed there landing above the same item. One
    /// not in the list's Open order is not asked for.
    #[cfg_attr(feature = "uniffi", uniffi(default = None))]
    pub before: Option<String>,
    /// Starred as it is made, in the same call: Starred's own draft
    /// (the web's `captureToFocus`), the item in a list as any other.
    #[cfg_attr(feature = "uniffi", uniffi(default = false))]
    pub star: bool,
    /// With `star`: straight above this starred item, wherever it
    /// lives (`None`, or one not starred: the end of Starred).
    #[cfg_attr(feature = "uniffi", uniffi(default = None))]
    pub star_before: Option<String>,
}

/// Capture: add one item to `list` (above `fields.before` when that is
/// one of the list's open items, else at the top with `top`, else the
/// end) with `fields` already on it, and return its id. One call, so
/// one undo step takes the item and its fields away together.
pub fn capture(
    cx: &Ctx,
    list: &str,
    text: &str,
    top: bool,
    fields: NewItemFields,
) -> anyhow::Result<String> {
    // An empty title is an untitled item: the capture surface made it
    // for a field picked before any title was typed.
    let at = fields.before.as_deref().and_then(|before| {
        cx.doc
            .open_item_ids(list)
            .iter()
            .position(|id| id == before)
    });
    let id = if let Some(at) = at {
        cx.doc.add_item_at(list, text, at)?
    } else if top {
        cx.doc.add_item_at(list, text, 0)?
    } else {
        cx.doc.add_item(list, text)?
    };
    if let Some(when) = &fields.when {
        set_when(cx, &id, Some(when))?;
        if fields.duration.is_some() {
            set_duration(cx, &id, fields.duration)?;
        }
        if fields.event {
            set_event(cx, &id, true)?;
        }
    } else if let Some(suggested) = &fields.when_suggested {
        set_when_suggested(cx, &id, Some(suggested))?;
    }
    if fields.place.is_some() {
        set_place(cx, &id, fields.place, fields.place_exact)?;
    }
    if let Some(state) = fields.state.filter(|s| *s != ItemState::Backlog) {
        set_state(cx, &id, state)?;
    }
    if fields.star {
        let home = super::moves::home_doc(cx)?;
        let index = fields
            .star_before
            .as_deref()
            .and_then(|b| home.focus_entries().iter().position(|e| e.item_id == b))
            .unwrap_or(usize::MAX);
        cx.lens.star(cx.doc, &id, index)?;
    }
    Ok(id)
}

/// Tick or untick: `Done`, or back to the open lane the item was
/// closed from (Backlog when it names none; `spec/data-model.md` "Set
/// lifecycle"). An untick of an open item changes nothing.
pub fn set_done(cx: &Ctx, id: &str, done: bool) -> anyhow::Result<()> {
    cx.doc.set_item_done(id, done)?;
    Ok(())
}

/// One item with what only its own page needs; the `item show --json`
/// row: the `item ls --json` row plus the fields below.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct ItemInfo {
    #[serde(flatten)]
    pub item: Item,
    /// Plain text; empty when the item has none.
    pub notes: String,
    /// The files the notes name that the workspace still has, in the
    /// notes' order (`spec/attachments.md` "Ownerless files"); absent
    /// from the JSON when there are none.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub files: Vec<ItemFile>,
    /// The item's list's name; absent for the reserved lists, which
    /// have no `ListMeta` row (clients label those).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub list_name: Option<String>,
    /// That list's emoji, when it has one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub list_icon: Option<String>,
    /// The item shows in Starred: Open, and referenced by Home's lens.
    pub starred: bool,
    /// The account asked to be alerted on arriving at the item's place
    /// (`spec/place-alerts.md`). The choice alone: whether it can
    /// alert (Open, a task, coordinates) is the reader's question.
    #[cfg_attr(feature = "uniffi", uniffi(default = false))]
    pub place_alert: bool,
}

/// The core view of one item, whatever its state (open, closed or
/// binned).
pub fn item_view(cx: &Ctx, id: &str) -> anyhow::Result<ItemView> {
    cx.doc
        .get_item(id)
        .ok_or_else(|| anyhow::anyhow!("item not found: {id}"))
}

/// [`item_view`] as the page's row.
pub fn item(cx: &Ctx, id: &str) -> anyhow::Result<ItemInfo> {
    Ok(item_info(cx, &item_view(cx, id)?))
}

/// The page's row for a view already in hand.
pub fn item_info(cx: &Ctx, item: &ItemView) -> ItemInfo {
    let list = cx.doc.get_list_meta(&item.list_id);
    ItemInfo {
        item: Item::from(item),
        notes: item.notes.clone(),
        files: monoplan_core::notes::files(&item.notes)
            .iter()
            .filter_map(|id| cx.doc.file(id))
            .map(|f| ItemFile::from(&f))
            .collect(),
        list_icon: list.as_ref().and_then(|l| l.icon.clone()),
        list_name: list.map(|l| l.name),
        starred: cx.lens.has(item),
        place_alert: cx.lens.alerts(&item.id),
    }
}

/// A live attachment by its id, whichever item owns it: what a file
/// named in the notes is. None when the workspace holds no such file.
pub fn file(cx: &Ctx, file_id: &str) -> Option<ItemFile> {
    cx.doc.file(file_id).as_ref().map(ItemFile::from)
}

/// Remove an attachment (`spec/attachments.md` "Mutations"). Permanent:
/// not an undo step, and the engine's housekeeping has the server
/// destroy the bytes once the removal has synced. The client asks
/// first.
pub fn remove_file(cx: &Ctx, file_id: &str) -> anyhow::Result<()> {
    cx.doc.remove_file(file_id)?;
    Ok(())
}

/// Move the item to any of the six workflow states.
pub fn set_state(cx: &Ctx, id: &str, state: ItemState) -> anyhow::Result<()> {
    cx.doc.set_item_lifecycle(id, state.into())?;
    Ok(())
}

/// Retitle the item.
pub fn set_text(cx: &Ctx, id: &str, text: &str) -> anyhow::Result<()> {
    cx.doc.edit_item_text(id, text)?;
    Ok(())
}

/// Move the item to `list` (its own when `None`: a reorder), at the
/// 1-based `pos` among that list's open items, the slot it ends up in;
/// no `pos` appends, and one past the end clamps to the end. Moving
/// into `events` makes the item an event; back out, a task again.
/// Inbox is a queue: a move into it goes to the end whatever `pos`
/// says, and a reorder within it is refused (`spec/inbox-plan.md`).
pub fn move_item(cx: &Ctx, id: &str, list: Option<&str>, pos: Option<usize>) -> anyhow::Result<()> {
    let list = match list {
        Some(list) => list.to_string(),
        None => item_view(cx, id)?.list_id,
    };
    // `move_item` counts the index over the projection without the
    // moving item, and clamps to the existing range.
    let index = match pos {
        Some(pos) => pos.saturating_sub(1),
        None => cx.doc.items_in_list(&list, true).len(),
    };
    cx.doc.move_item(id, &list, index)?;
    Ok(())
}

/// Set the planned date, or clear it and the duration (`None`):
/// `YYYY-MM-DD`, `YYYY-MM-DDTHH:MM` (wall time on this device; an item
/// fixed to a zone stays in it), or `YYYY-MM-DDTHH:MM[Zone]` (that time
/// in that zone). The core validates.
pub fn set_when(cx: &Ctx, id: &str, when: Option<&str>) -> anyhow::Result<()> {
    cx.doc.set_item_when(id, when)?;
    Ok(())
}

/// Fix the item's timed `when` to an IANA zone, keeping its clock
/// digits, or make it floating again at the time this device shows
/// (`None`).
pub fn set_when_zone(cx: &Ctx, id: &str, zone: Option<&str>) -> anyhow::Result<()> {
    cx.doc.set_item_when_zone(id, zone)?;
    Ok(())
}

/// Mark the item an event (it needs a date), or a task again.
pub fn set_event(cx: &Ctx, id: &str, event: bool) -> anyhow::Result<()> {
    cx.doc.set_item_event(id, event)?;
    Ok(())
}

/// Set how the event repeats, or stop it (`None`). Only an event
/// repeats; the core refuses anything else.
pub fn set_repeat(cx: &Ctx, id: &str, rule: Option<RepeatRule>) -> anyhow::Result<()> {
    let repeat = match rule.map(String::from) {
        Some(rule) => Some(
            Repeat::parse(&rule).ok_or_else(|| anyhow::anyhow!("unknown repeat rule: {rule}"))?,
        ),
        None => None,
    };
    cx.doc.set_item_repeat(id, repeat)?;
    Ok(())
}

/// Raise a date suggestion (`when`-shaped) on the item, or dismiss the
/// pending one (`None`). Setting `when` to the same value accepts it.
pub fn set_when_suggested(cx: &Ctx, id: &str, when: Option<&str>) -> anyhow::Result<()> {
    cx.doc.set_item_when_suggested(id, when)?;
    Ok(())
}

/// Set the duration in whole minutes, or clear it (`None`).
pub fn set_duration(cx: &Ctx, id: &str, minutes: Option<u32>) -> anyhow::Result<()> {
    cx.doc.set_item_duration(id, minutes)?;
    Ok(())
}

/// Assign the item to one member by account id, or unassign it
/// (`None`). The id is not checked against the member list: callers
/// offer members (`monoplan_engine::sharing::members`).
pub fn set_assignee(cx: &Ctx, id: &str, assignee: Option<&str>) -> anyhow::Result<()> {
    cx.doc.set_item_assignee(id, assignee)?;
    Ok(())
}

/// The top-ranked known place whose folded label equals `label`'s, if
/// any. A prefix match is not enough: `--place gy` must not become
/// "Gym".
fn known_place(suggestions: &[PlaceSuggestion], label: &str) -> Option<monoplan_core::Place> {
    let want = fold_label(label);
    suggestions
        .iter()
        .find(|s| fold_label(&s.place.label) == want)
        .map(|s| s.place.clone())
}

/// Set the item's place, or clear it (`None`). A place with
/// coordinates or an address is written as given. A bare label that
/// matches a place already on some item of any open workspace
/// (case-insensitively, `spec/place-plan.md` "Reuse") takes that place
/// whole, coordinates and address included, unless `exact`, which
/// writes just the label. Validation lives in the core.
pub fn set_place(cx: &Ctx, id: &str, place: Option<Place>, exact: bool) -> anyhow::Result<()> {
    let value = place.map(|place| {
        let bare = place.lat.is_none() && place.lon.is_none() && place.address.is_none();
        let known = if bare && !exact {
            known_place(
                &place_suggestions(cx.open_docs.iter().copied(), &place.label, 0),
                &place.label,
            )
        } else {
            None
        };
        known.unwrap_or_else(|| place.into())
    });
    cx.doc.set_item_place(id, value.as_ref())?;
    Ok(())
}

/// Ask for (`on`) or stop an alert on arriving at the item's place
/// (`spec/place-alerts.md`). The choice is the account's, held in Home
/// whatever workspace the item is in (`Lens`), so no other member sees
/// it. Turning it on needs a place with coordinates.
pub fn set_place_alert(cx: &Ctx, id: &str, on: bool) -> anyhow::Result<()> {
    if on {
        let item = item_view(cx, id)?;
        let pinned = item
            .place
            .is_some_and(|p| p.lat.is_some() && p.lon.is_some());
        anyhow::ensure!(pinned, "an alert needs a place with coordinates");
    }
    cx.lens.set_alert(id, on)
}

/// Star the item at Starred's 0-based entry `index` (`usize::MAX`
/// appends). Starred is Home's whatever workspace the item is in
/// (`Lens`). No-op when already starred or not Open.
pub fn star(cx: &Ctx, id: &str, index: usize) -> anyhow::Result<()> {
    cx.lens.star(cx.doc, id, index)
}

/// Unstar the item; the item itself is untouched.
pub fn unstar(cx: &Ctx, id: &str) -> anyhow::Result<()> {
    cx.lens.unstar(id)
}

/// Send the item to the bin, or restore it from there. Only the mask
/// changes: the workflow state under it is kept, so a done-then-binned
/// item comes back into Done and an open one into its list where it was.
pub fn set_binned(cx: &Ctx, id: &str, binned: bool) -> anyhow::Result<()> {
    cx.doc.set_item_binned(id, binned)?;
    Ok(())
}

/// Copy the item beside itself in its own list and return the copy's
/// id. With `star`, a starred original's copy is starred in the slot
/// under it; an unstarred original's copy is left unstarred.
pub fn duplicate(cx: &Ctx, id: &str, star: bool) -> anyhow::Result<String> {
    let copy = cx.doc.duplicate_item(id)?;
    if star && let Some(at) = cx.lens.position(id) {
        cx.lens.star(cx.doc, &copy, at + 1)?;
    }
    Ok(copy)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Lens;
    use monoplan_core::{Doc, LIST_INBOX};

    #[test]
    fn capture_adds_the_item_with_its_fields() {
        let doc = Doc::new().unwrap();
        let lens = Lens::home(&doc);
        let docs = [&doc];
        let cx = Ctx::bare(&doc, &docs, &lens);
        add_items(&cx, LIST_INBOX, &["First".into()], false).unwrap();
        let id = capture(
            &cx,
            LIST_INBOX,
            "Dentist",
            false,
            NewItemFields {
                when: Some("2026-11-21T09:00".into()),
                duration: Some(45),
                event: true,
                place: Some(Place {
                    label: "Clinic".into(),
                    lat: None,
                    lon: None,
                    address: None,
                    reference: None,
                }),
                place_exact: true,
                // A date was picked: the title's own is not asked about.
                when_suggested: Some("2026-11-27".into()),
                state: None,
                before: None,
                star: false,
                star_before: None,
            },
        )
        .unwrap();
        let made = item(&cx, &id).unwrap().item;
        assert_eq!(made.text, "Dentist");
        assert_eq!(made.when.as_deref(), Some("2026-11-21T09:00"));
        assert_eq!(made.duration, Some(45));
        assert!(made.event);
        assert_eq!(made.place.map(|p| p.label).as_deref(), Some("Clinic"));
        assert_eq!(made.when_suggested, None);

        let plain = capture(
            &cx,
            LIST_INBOX,
            "Call friday",
            false,
            NewItemFields {
                when_suggested: Some("2026-11-27".into()),
                ..Default::default()
            },
        )
        .unwrap();
        let made = item(&cx, &plain).unwrap().item;
        assert_eq!(made.when, None);
        assert_eq!(made.when_suggested.as_deref(), Some("2026-11-27"));
        // At the end of its list, after what was there.
        let order: Vec<String> = items(&cx, LIST_INBOX, false)
            .unwrap()
            .into_iter()
            .map(|i| i.text)
            .collect();
        assert_eq!(order, ["First", "Call friday"]);
    }

    /// `before` puts each item straight above that open item: a run
    /// typed in one place keeps its order.
    #[test]
    fn capture_before_lands_above_the_item() {
        let doc = Doc::new().unwrap();
        let lens = Lens::home(&doc);
        let docs = [&doc];
        let cx = Ctx::bare(&doc, &docs, &lens);
        let list = doc.add_list("Work").unwrap();
        let ids = add_items(&cx, &list, &["A".into(), "B".into()], false).unwrap();
        let before = |key: &str| NewItemFields {
            before: Some(key.to_owned()),
            ..Default::default()
        };
        capture(&cx, &list, "1", false, before(&ids[1])).unwrap();
        capture(&cx, &list, "2", false, before(&ids[1])).unwrap();
        let texts: Vec<String> = items(&cx, &list, false)
            .unwrap()
            .into_iter()
            .map(|i| i.text)
            .collect();
        assert_eq!(texts, ["A", "1", "2", "B"]);
        // Gone from the list: the end, as asked.
        capture(&cx, &list, "End", false, before("nope")).unwrap();
        let last = items(&cx, &list, false).unwrap().pop().unwrap().text;
        assert_eq!(last, "End");
    }

    /// `star` stars the item it makes, above `star_before` (the end
    /// with none, or one not starred), in the call that makes it.
    #[test]
    fn capture_stars_above_the_starred_item() {
        let doc = Doc::new().unwrap();
        let lens = Lens::home(&doc);
        let docs = [&doc];
        let cx = Ctx::bare(&doc, &docs, &lens);
        let ids = add_items(&cx, LIST_INBOX, &["A".into(), "B".into()], false).unwrap();
        for id in &ids {
            doc.add_to_focus(id, usize::MAX).unwrap();
        }
        let star = |before: Option<&str>| NewItemFields {
            star: true,
            star_before: before.map(str::to_owned),
            ..Default::default()
        };
        let one = capture(&cx, LIST_INBOX, "1", false, star(Some(&ids[1]))).unwrap();
        let end = capture(&cx, LIST_INBOX, "End", false, star(None)).unwrap();
        let gone = capture(&cx, LIST_INBOX, "Gone", false, star(Some("nope"))).unwrap();
        let plain = capture(&cx, LIST_INBOX, "Plain", false, NewItemFields::default()).unwrap();
        let order: Vec<String> = doc.focus_entries().into_iter().map(|e| e.item_id).collect();
        assert_eq!(order, [ids[0].clone(), one, ids[1].clone(), end, gone]);
        assert!(!order.contains(&plain));
    }

    /// The `--json` row is pinned here, field for field: what every
    /// script decodes.
    #[test]
    fn item_serialises_as_the_ls_json_row() {
        let doc = Doc::new().unwrap();
        let lens = Lens::home(&doc);
        let docs = [&doc];
        let cx = Ctx::bare(&doc, &docs, &lens);
        let id = add_items(&cx, LIST_INBOX, &["Gym".into()], false)
            .unwrap()
            .remove(0);
        doc.set_item_when(&id, Some("2026-11-14T09:00")).unwrap();
        doc.set_item_place(
            &id,
            Some(&monoplan_core::Place {
                label: "Gym".into(),
                lat: Some(1.5),
                lon: Some(2.5),
                address: None,
                reference: Some("osm:node/1".into()),
            }),
        )
        .unwrap();
        set_done(&cx, &id, true).unwrap();

        let rows = items(&cx, LIST_INBOX, true).unwrap();
        let row = rows.iter().find(|r| r.id == id).unwrap();
        assert_eq!(row.state, ItemState::Done);
        let json = serde_json::to_value(row).unwrap();
        let keys: Vec<&str> = json
            .as_object()
            .unwrap()
            .keys()
            .map(String::as_str)
            .collect();
        // Unset optionals that the old row skipped are absent; the
        // three stamps are always there, null when unset.
        for k in ["created_by", "assignee", "when_suggested", "event"] {
            assert!(!keys.contains(&k), "{k} should be absent: {json}");
        }
        assert_eq!(json["state"], "done");
        assert_eq!(json["when"], "2026-11-14T09:00");
        assert!(json["started_at"].is_null());
        assert!(json["binned_at"].is_null());
        assert_eq!(
            json["place"],
            serde_json::json!({"label": "Gym", "lat": 1.5, "lon": 2.5, "ref": "osm:node/1"})
        );
        // Open items only without `include_done`.
        assert!(
            items(&cx, LIST_INBOX, false)
                .unwrap()
                .iter()
                .all(|r| r.id != id)
        );
    }

    #[test]
    fn in_progress_serialises_as_the_canonical_name() {
        for s in [
            WorkflowState::Backlog,
            WorkflowState::Todo,
            WorkflowState::InProgress,
            WorkflowState::Review,
            WorkflowState::Done,
            WorkflowState::Cancelled,
        ] {
            assert_eq!(
                serde_json::to_value(ItemState::from(s)).unwrap(),
                serde_json::Value::String(s.name().into())
            );
        }
    }

    fn suggestion(
        label: &str,
        coords: Option<(f64, f64)>,
        address: Option<&str>,
        count: usize,
    ) -> PlaceSuggestion {
        PlaceSuggestion {
            place: monoplan_core::Place {
                label: label.to_string(),
                lat: coords.map(|c| c.0),
                lon: coords.map(|c| c.1),
                address: address.map(str::to_string),
                reference: None,
            },
            count,
            last_used: 0,
        }
    }

    #[test]
    fn known_place_needs_a_whole_label_match() {
        let rows = [
            suggestion("Gym", Some((1.0, 2.0)), None, 3),
            suggestion("Gymnasium", Some((3.0, 4.0)), None, 1),
        ];
        assert_eq!(known_place(&rows, "gym").unwrap().lat, Some(1.0));
        assert_eq!(known_place(&rows, "GYM ").unwrap().lat, Some(1.0));
        assert!(known_place(&rows, "gy").is_none());
        assert!(known_place(&rows, "home").is_none());
    }
}
