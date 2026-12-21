//! Loro CRDT layer: typed mutations, persistence, op-stream framing,
//! and a deterministic logical-state fingerprint.
//!
//! Layout matches `spec/data-model.md` (schema v4):
//! - root container `items` (`LoroMap`) — keyed by the item's stable
//!   UUID; each value is a child `LoroMap` with `id`, `text`,
//!   `location`, `created_at`, optional `notes`, optional `lifecycle`
//!   (the atomic workflow register `[state, at]`), optional `binned_at`
//!   (the bin mask), and the optional reflection stamps `started_at` /
//!   `done_at`. The resolved lifecycle is the register's state, masked
//!   by `binned_at` while that is present (`spec/data-model.md`
//!   "Lifecycle"). An absent/unparseable register reads as
//!   `[Backlog, created_at]`.
//! - root container `lists` (`LoroMovableList`) — each entry is a
//!   `LoroMap` with `id`, `name`, `created_at`.
//! - root container `settings` (`LoroMap`) — account-wide synced
//!   workspace settings not owned by a specific list row.
//! - one root container `order/<list-id>` (`LoroMovableList`) per
//!   logical list — **scalar entries only**, each an encoded
//!   `"<item_id>:<placement_id>"` string. Ordering lives here;
//!   everything else lives on the item map. There is no document-wide
//!   item list: reordering one list touches only that list's container.
//!
//! An item's `location` is a single atomic register encoding
//! `"<list_id>:<placement_id>"`. It is authoritative for membership;
//! an order entry is *visible* only when its placement matches the
//! item's current location (see `spec/data-model.md` "Projection
//! invariants"). Stale/duplicate entries left behind by concurrent
//! cross-list moves are harmless and cleaned by [`Doc::reconcile`].
//!
//! Binned is a lifecycle & items keep their location. Two well-known
//! One well-known
//! list id is *reserved*: [`LIST_INBOX`]. It has **no ListMeta row** and
//! clients render it with a hardcoded label ("Inbox"). Inbox is the absence of a list
//! (`spec/inbox-plan.md`): its items carry no `location`, it has no order
//! container, and it sorts by arrival; `inbox` is only the id the API
//! names that bucket by. `events` is a real location with an order
//! container but no list or board view: its items surface only on the
//! calendar (`spec/events-plan.md`).
//!
//! The struct holds a `last_persisted_vv` — the local WAL capture
//! cursor. Everything at or below it has been durably appended to the
//! local encrypted WAL (see `spec/local-storage.md`); `pending_export`
//! hands the replica exactly the commits past it. This cursor is about
//! *local durability only* — what the server has is tracked separately
//! by the replica's `server_known_vv`.

#[cfg(not(target_arch = "wasm32"))]
use std::time::{SystemTime, UNIX_EPOCH};

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{Arc, Mutex};

use loro::event::{Diff as LoroDiff, DiffEvent, ListDiffItem};
use loro::{
    CommitOptions, Container, ContainerID, EventTriggerKind, ExportMode, IdSpan, Index, LoroDoc,
    LoroMap, LoroMovableList, LoroValue, Subscription, TextDelta, UndoManager, ValueOrContainer,
    VersionVector,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::crypto::{AEAD_NONCE_LEN, Dek};
use crate::events::AppEvent;
use crate::places::{PlaceSuggestion, place_uses};
use crate::search::{SearchIndex, SearchResult};
use crate::zone;
use monoplan_protocol::EncryptedBlob;

pub const LIST_INBOX: &str = "inbox";
pub const INBOX_NAME: &str = "Inbox";
/// The single onboarding item every new workspace's Inbox opens with,
/// whichever client created the doc (`Doc::seed_welcome`). Kept
/// literal: user-list content is user-authored plain text, not
/// localized.
pub const WELCOME_ITEM: &str = "👋 Welcome to Monoplan";
const ROOT_ITEMS: &str = "items";
const ROOT_LISTS: &str = "lists";
const ROOT_SETTINGS: &str = "settings";
/// Root-container name prefix for per-list order containers:
/// `order/events`, `order/<list-uuid>` (Inbox has none; an old doc's
/// `order/inbox` is dead history). The container for a deleted list
/// is simply never projected again (root containers can't be removed).
const ORDER_PREFIX: &str = "order/";
/// Reserved singleton container name: the curated Focus lens
/// (`spec/focus.md`). A `LoroMovableList` of encoded `FocusRef` scalars
/// — never child containers, same discipline as order containers. Its
/// own element order *is* the Focus order.
const FOCUS_CONTAINER: &str = "focus";
/// Root `LoroMap` of the items whose owner asked to be alerted on
/// arriving at their place (`spec/place-alerts.md`): item id → `true`,
/// the key deleted to turn it off. Written in Home only, so the choice
/// is the account's own, on every device and in no shared doc. Keyed
/// by the bare item id, whichever doc the item lives in: ids are
/// unique across docs and survive a cross-doc move.
const PLACE_ALERTS_CONTAINER: &str = "place_alerts";

const KEY_ID: &str = "id";
const KEY_TEXT: &str = "text";
const KEY_NOTES: &str = "notes";
/// Commit origin prefix for notes delta writes (`spec/notes-plan.md`
/// Phase 2). Every notes write carries it (`apply_notes_delta` is the
/// only notes write). The workspace `UndoManager` excludes it, so typing
/// in an open notes editor never lands on the workspace undo stack; the
/// editor's own history owns notes undo while it is focused, and the
/// client records one session-level step of its own at blur (the web
/// store's `endNotesSession`).
pub const NOTES_ORIGIN_PREFIX: &str = "notes:";
/// Commit origin for maintenance sweeps (`reconcile`): repairs that
/// change no visible projection. Excluded from the workspace
/// `UndoManager` so a background sweep never becomes the user's next
/// undo step (`spec/sync-protocol.md` "Commit origin tagging").
pub const SWEEP_ORIGIN: &str = "sweep";
/// Commit origin for removing an attachment (`Doc::remove_file`). The
/// removal is permanent: the server destroys the bytes as soon as a
/// client acts on the mark, so there is nothing an undo could bring
/// back. Excluded from the workspace `UndoManager`
/// (`spec/attachments.md` "Marked for purge").
pub const FILE_REMOVE_ORIGIN: &str = "file-remove";
/// Commit origin for display settings: a list's saved default view,
/// the list-count toggle, the calendar's hidden docs. They change how
/// the workspace is shown, not what is in it, so they are excluded from the workspace `UndoManager`: undo
/// after a view change reverses the user's last edit, never the view
/// (`spec/sync-protocol.md` "Commit origin tagging").
pub const VIEW_ORIGIN: &str = "view";
/// Atomic location register: `"<list_id>:<placement_id>"`. Written as
/// one scalar so list membership and placement can never be torn apart
/// by concurrent edits. See `Location`. An item in Inbox has **no**
/// location: Inbox is the absence of a list (`spec/inbox-plan.md`), so a
/// move into it deletes the key. A leftover `inbox:<placement>` from an
/// older doc reads the same.
const KEY_LOCATION: &str = "location";
/// Atomic workflow register (`spec/data-model.md` "Lifecycle"): a plain
/// `LoroValue` list `[state, at]` — the current `WorkflowState` code
/// (`0..=5`) and the unix millis it was entered. Whole-value LWW, so
/// state and timestamp can never be torn apart by concurrent edits.
/// Absent ≡ `[Backlog, created_at]`; new items omit it.
const KEY_LIFECYCLE: &str = "lifecycle";
/// Reflection stamp: set (write-once) the first time the item enters
/// In Progress; never cleared. Feeds analytics; no view reads it.
const KEY_STARTED_AT: &str = "started_at";
/// Optional planned date: a floating local `YYYY-MM-DD` (all-day) or
/// `YYYY-MM-DDTHH:MM` (timed) wall-clock intent. Absent ≡ unset; the
/// mutation deletes the key when cleared. Shape-discriminated, one
/// register, so date and time can never tear under concurrent edit.
/// Validated in `set_item_when`; see `spec/calendar-plan.md`.
const KEY_WHEN: &str = "when";
/// Optional pending date suggestion: a `when`-shaped value a client
/// read out of the title as it was typed, waiting for the user's yes
/// or no. Never a plan by itself: views show it only while `when` is
/// unset. Accepting moves it into `when`; declining deletes the key,
/// so "no" is simply absence. See `set_item_when_suggested` and
/// `spec/calendar-plan.md` ("Typed date phrases").
const KEY_WHEN_SUGGESTED: &str = "when_suggested";
/// Optional event flag: `true` marks the item's `when` as something that
/// happens rather than something to do (`spec/events-plan.md`). Absent ≡
/// not an event; the mutation deletes the key when cleared. Effective
/// only beside a `when` (see [`is_event`]): the two are independent
/// registers, so a flag left without a date by concurrent edits is
/// inert rather than invalid.
const KEY_EVENT: &str = "event";
/// Optional duration in whole minutes (`1..=MAX_DURATION_MINUTES`), a
/// length rather than an end so that moving `when` on one device and
/// setting the length on another can never produce an item that ends
/// before it starts. Meaningful only beside a timed `when`; views ignore
/// it otherwise. Absent ≡ unset; the mutation deletes the key when
/// cleared. Validated in `set_item_duration`; see `spec/calendar-plan.md`.
const KEY_DURATION: &str = "duration";
/// Upper bound on `duration`: one year of minutes (365 days). A typo
/// guard, not a model limit; raised from a week on 2026-11-02 once
/// all-day spans read the same register as days.
pub const MAX_DURATION_MINUTES: u32 = 365 * 24 * 60;
/// Length written beside a timed `when` that lands on an item with no
/// duration yet: a start implies an end, and an hour is the calendar
/// default. See `set_item_when`.
pub const DEFAULT_DURATION_MINUTES: u32 = 60;
/// Minutes in a day: where a span stops being one sitting and becomes
/// an event (`spans_days`).
const DAY_MINUTES: u32 = 24 * 60;
/// Optional place register (`spec/place-plan.md`): one atomic plain
/// `LoroValue` map `{label, lat?, lon?, address?, ref?}` so a label and
/// its coordinates can never be torn apart by concurrent edits (the
/// `lifecycle` pattern, as a map). Absent ≡ unset; the mutation deletes
/// the key when cleared. Validated in `set_item_place`; a malformed or
/// out-of-range value written by another client reads as unset.
const KEY_PLACE: &str = "place";
/// Upper bound on a place label, in chars.
pub const MAX_PLACE_LABEL_CHARS: usize = 200;
/// Upper bound on a place address or provider ref, in chars.
pub const MAX_PLACE_DETAIL_CHARS: usize = 500;

/// Subtasks (`spec/subtasks.md`): a mergeable `LoroMovableList` child of
/// the item map, absent until the first subtask is added. Each element
/// is one atomic plain `LoroValue` map `{id, text, done?}` (the `place`
/// pattern), so a subtask's text and tick are written together and two
/// members ticking different subtasks both land. Concurrent writes to
/// the *same* subtask are last-writer-wins on the whole node.
const KEY_SUBTASKS: &str = "subtasks";
/// Upper bound on one subtask's text, in chars.
pub const MAX_SUBTASK_TEXT_CHARS: usize = 500;
/// Upper bound on the subtasks one item holds.
pub const MAX_SUBTASKS: usize = 200;

/// One subtask: a text node with done / not done, owned by its parent
/// item. Not an item: no location, no dates, no lifecycle. `id` is
/// stable across renames, ticks and reorders, and is unique within the
/// parent only.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Subtask {
    pub id: String,
    pub text: String,
    #[serde(skip_serializing_if = "std::ops::Not::not", default)]
    pub done: bool,
}

impl Subtask {
    fn to_loro_value(&self) -> LoroValue {
        let mut m: Vec<(String, LoroValue)> = vec![
            ("id".into(), self.id.as_str().into()),
            ("text".into(), self.text.as_str().into()),
        ];
        if self.done {
            m.push(("done".into(), true.into()));
        }
        LoroValue::Map(m.into())
    }

    /// Anything that is not a well-formed node (a stray write, a newer
    /// shape) reads as absent.
    fn from_loro_value(value: &LoroValue) -> Option<Subtask> {
        let LoroValue::Map(m) = value else {
            return None;
        };
        let str_of = |k: &str| match m.get(k) {
            Some(LoroValue::String(s)) => Some(s.to_string()),
            _ => None,
        };
        let id = str_of("id").filter(|s| !s.is_empty())?;
        let text = str_of("text").filter(|s| !s.is_empty())?;
        let done = matches!(m.get("done"), Some(LoroValue::Bool(true)));
        Some(Subtask { id, text, done })
    }
}

/// Well-formed subtask nodes, each with its index in the raw list.
type SubtaskNodes = Vec<(usize, Subtask)>;

/// Trim and bound a subtask's text; empty or overlong is `Invalid`.
fn normalize_subtask_text(text: &str) -> Result<String, DocError> {
    let text = text.trim();
    if text.is_empty() {
        return Err(DocError::Invalid("subtask text is empty".into()));
    }
    if text.chars().count() > MAX_SUBTASK_TEXT_CHARS {
        return Err(DocError::Invalid("subtask text is too long".into()));
    }
    Ok(text.to_string())
}

/// Root container of attachments (`spec/attachments.md`): a `LoroMap`
/// keyed by file id, each value one atomic plain `LoroValue` map
/// `{item, name, mime, size, key, created_at, created_by?, to_purge?}`
/// (the `place` pattern). The entry names its owner item; there is no per-item list
/// of file ids. Additive within schema v4.
const ROOT_FILES: &str = "files";
/// Entry key of the purge mark: the unix millis an attachment was
/// removed (by itself, or with its item). A marked entry is in no
/// view; it stays in the doc as the durable instruction to tombstone
/// its blob, so a removal made offline is acted on by whichever client
/// is next online instead of waiting for the sweep.
const KEY_TO_PURGE: &str = "to_purge";
const KEY_DESTROY: &str = "destroy";
/// Upper bound on an attachment's name, in bytes.
pub const MAX_FILE_NAME_BYTES: usize = 255;
/// Upper bound on an attachment's media type, in bytes.
pub const MAX_FILE_MIME_BYTES: usize = 255;
/// Length of a file key: the XChaCha20-Poly1305 key its blob is sealed
/// under.
pub const FILE_KEY_LEN: usize = 32;

/// One attachment as its item shows it (`spec/attachments.md`): the
/// `files` entry without its key and its owner. `name` and `mime` are
/// what the attaching client wrote: display and open-with only, never
/// trusted (a host that saves the file sanitises the name itself).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ItemFile {
    pub id: String,
    pub name: String,
    pub mime: String,
    /// Plaintext bytes.
    pub size: u64,
    pub created_at: i64,
    /// Account id of whoever attached it, when that client knew it.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub created_by: Option<String>,
}

/// An attachment in export form. `export_json` carries `{id, name, mime,
/// size}` alone: the bytes are not in the dump, so `import_json` ignores
/// the field. `export_items` (a cross-doc move) carries the rest too,
/// the key included, which is what lets `adopt_items` write the entry
/// in the doc the blob was copied to.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExportFile {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub mime: String,
    pub size: u64,
    /// The file key as 64 lowercase hex characters.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub created_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub created_by: Option<String>,
}

/// One whole `files` entry: the view, its owner item and its key.
struct FileEntry {
    item: String,
    file: ItemFile,
    key: [u8; FILE_KEY_LEN],
    /// Unix millis the entry was marked for purge: removed as far as
    /// any view goes, and waiting for a client to tombstone its blob
    /// and then delete it (`Doc::files_to_purge`). `None` ≡ live.
    to_purge: Option<i64>,
    /// With `to_purge`: the removal was deliberate and permanent
    /// (`remove_file`, a hard delete), so the client asks the server
    /// to destroy the bytes at once instead of tombstoning them
    /// (`Doc::files_to_destroy`). Means nothing on a live entry.
    destroy: bool,
}

impl FileEntry {
    fn to_loro_value(&self) -> LoroValue {
        let mut m: Vec<(String, LoroValue)> = vec![
            ("item".into(), self.item.as_str().into()),
            ("name".into(), self.file.name.as_str().into()),
            ("mime".into(), self.file.mime.as_str().into()),
            ("size".into(), (self.file.size as i64).into()),
            ("key".into(), LoroValue::Binary(self.key.to_vec().into())),
            (KEY_CREATED_AT.into(), self.file.created_at.into()),
        ];
        if let Some(by) = &self.file.created_by {
            m.push((KEY_CREATED_BY.into(), by.as_str().into()));
        }
        if let Some(t) = self.to_purge {
            m.push((KEY_TO_PURGE.into(), t.into()));
            if self.destroy {
                m.push((KEY_DESTROY.into(), true.into()));
            }
        }
        LoroValue::Map(m.into())
    }

    /// Anything that is not a well-formed entry under a well-formed id
    /// (a stray write, a newer shape) reads as absent.
    fn from_loro_value(id: &str, value: &LoroValue) -> Option<FileEntry> {
        if !is_well_formed_id(id) {
            return None;
        }
        let LoroValue::Map(m) = value else {
            return None;
        };
        let str_of = |k: &str| match m.get(k) {
            Some(LoroValue::String(s)) => Some(s.to_string()),
            _ => None,
        };
        let int_of = |k: &str| match m.get(k) {
            Some(LoroValue::I64(n)) => Some(*n),
            _ => None,
        };
        let key = match m.get("key") {
            Some(LoroValue::Binary(b)) => <[u8; FILE_KEY_LEN]>::try_from(b.as_slice()).ok()?,
            _ => return None,
        };
        Some(FileEntry {
            item: str_of("item").filter(|s| !s.is_empty())?,
            file: ItemFile {
                id: id.to_string(),
                name: normalize_file_name(&str_of("name")?).ok()?,
                mime: normalize_file_mime(&str_of("mime").unwrap_or_default()).ok()?,
                size: u64::try_from(int_of("size")?).ok()?,
                created_at: int_of(KEY_CREATED_AT)?,
                created_by: str_of(KEY_CREATED_BY).filter(|s| !s.is_empty()),
            },
            key,
            to_purge: int_of(KEY_TO_PURGE),
            destroy: matches!(m.get(KEY_DESTROY), Some(LoroValue::Bool(true))),
        })
    }
}

/// Trim and bound an attachment's name: empty, over
/// `MAX_FILE_NAME_BYTES` or holding a control character is `Invalid`.
fn normalize_file_name(name: &str) -> Result<String, DocError> {
    let name = name.trim();
    if name.is_empty() {
        return Err(DocError::Invalid("file name is empty".into()));
    }
    if name.len() > MAX_FILE_NAME_BYTES {
        return Err(DocError::Invalid(format!(
            "file name must be at most {MAX_FILE_NAME_BYTES} bytes"
        )));
    }
    if name.chars().any(char::is_control) {
        return Err(DocError::Invalid(
            "file name holds a control character".into(),
        ));
    }
    Ok(name.to_string())
}

/// Trim and bound an attachment's media type. Empty is fine (unknown).
fn normalize_file_mime(mime: &str) -> Result<String, DocError> {
    let mime = mime.trim();
    if mime.len() > MAX_FILE_MIME_BYTES || mime.chars().any(char::is_control) {
        return Err(DocError::Invalid("file media type is malformed".into()));
    }
    Ok(mime.to_string())
}

/// A file key from its export form (64 hex characters).
fn parse_file_key(hex_key: &str) -> Option<[u8; FILE_KEY_LEN]> {
    let mut key = [0u8; FILE_KEY_LEN];
    hex::decode_to_slice(hex_key, &mut key).ok()?;
    Some(key)
}

/// Disposable mirror of the live entries of the `files` container
/// (one marked for purge is in neither map), rebuilt whole whenever it
/// changes (attachments are few). What `ItemView.files` reads.
#[derive(Default)]
struct FileIndex {
    /// item id → its attachments in `(created_at, id)` order. Keyed by
    /// whatever the entry names, so an entry whose item is gone (or not
    /// here yet) waits under that id.
    by_item: HashMap<String, Vec<ItemFile>>,
    /// file id → owner item id.
    owner: HashMap<String, String>,
}

/// A named place, optionally pinned to coordinates. `label` is the
/// user-facing name and the only required part; `lat` / `lon` are WGS84
/// decimal degrees and come as a pair or not at all; `address` is a
/// display-only formatted address from whatever geocoder found it;
/// `reference` is an opaque provider hint (`osm:node/123`) that nothing
/// depends on. See `spec/place-plan.md`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Place {
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub lat: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub lon: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub address: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", default, rename = "ref")]
    pub reference: Option<String>,
}

// Coordinates are finite by construction (`Place::normalized` rejects
// NaN and infinities, and `read_place` drops them), so `PartialEq` is an
// equivalence on every `Place` that can exist.
impl Eq for Place {}

impl Place {
    /// Validate and canonicalise: trims every string, drops empty
    /// optionals, requires a non-empty label within the length bounds,
    /// and requires `lat` / `lon` to be both present (finite, in range)
    /// or both absent.
    pub fn normalized(&self) -> Result<Place, DocError> {
        let label = self.label.trim();
        if label.is_empty() {
            return Err(DocError::Invalid("place label must not be empty".into()));
        }
        if label.chars().count() > MAX_PLACE_LABEL_CHARS {
            return Err(DocError::Invalid(format!(
                "place label must be at most {MAX_PLACE_LABEL_CHARS} chars"
            )));
        }
        let (lat, lon) = match (self.lat, self.lon) {
            (None, None) => (None, None),
            (Some(lat), Some(lon)) => {
                if !lat.is_finite() || !(-90.0..=90.0).contains(&lat) {
                    return Err(DocError::Invalid(format!("place lat out of range: {lat}")));
                }
                if !lon.is_finite() || !(-180.0..=180.0).contains(&lon) {
                    return Err(DocError::Invalid(format!("place lon out of range: {lon}")));
                }
                (Some(lat), Some(lon))
            }
            _ => {
                return Err(DocError::Invalid(
                    "place lat and lon must be set together".into(),
                ));
            }
        };
        let detail = |v: &Option<String>, what: &str| -> Result<Option<String>, DocError> {
            let Some(s) = v.as_deref().map(str::trim).filter(|s| !s.is_empty()) else {
                return Ok(None);
            };
            if s.chars().count() > MAX_PLACE_DETAIL_CHARS {
                return Err(DocError::Invalid(format!(
                    "place {what} must be at most {MAX_PLACE_DETAIL_CHARS} chars"
                )));
            }
            Ok(Some(s.to_string()))
        };
        Ok(Place {
            label: label.to_string(),
            lat,
            lon,
            address: detail(&self.address, "address")?,
            reference: detail(&self.reference, "ref")?,
        })
    }

    fn to_loro_value(&self) -> LoroValue {
        let mut m: Vec<(String, LoroValue)> = vec![("label".into(), self.label.as_str().into())];
        if let (Some(lat), Some(lon)) = (self.lat, self.lon) {
            m.push(("lat".into(), lat.into()));
            m.push(("lon".into(), lon.into()));
        }
        if let Some(a) = &self.address {
            m.push(("address".into(), a.as_str().into()));
        }
        if let Some(r) = &self.reference {
            m.push(("ref".into(), r.as_str().into()));
        }
        LoroValue::Map(m.into())
    }

    fn from_loro_value(value: &LoroValue) -> Option<Place> {
        let LoroValue::Map(m) = value else {
            return None;
        };
        let str_of = |k: &str| -> Option<String> {
            match m.get(k) {
                Some(LoroValue::String(s)) => Some(s.to_string()),
                _ => None,
            }
        };
        let num_of = |k: &str| -> Option<f64> {
            match m.get(k) {
                Some(LoroValue::Double(d)) => Some(*d),
                Some(LoroValue::I64(n)) => Some(*n as f64),
                _ => None,
            }
        };
        Place {
            label: str_of("label")?,
            lat: num_of("lat"),
            lon: num_of("lon"),
            address: str_of("address"),
            reference: str_of("ref"),
        }
        .normalized()
        .ok()
    }
}
const KEY_NAME: &str = "name";
/// Optional per-list display icon, stored verbatim: `"svg:<name>"` or
/// `"svg:<name>:<colour>"` from the curated set (`spec/data-model.md`,
/// ListMeta), or a literal emoji grapheme from clients that still write
/// one. Absent/empty means "no icon, render the built-in fallback".
const KEY_ICON: &str = "icon";
/// Optional saved default view for a list — the lens a client renders
/// before the user overrides it locally. One **encoded scalar string**
/// (`DefaultView`, e.g. `"board:backlog,in_progress,done"`), so the mode
/// and the visible-lane set can never be torn apart by concurrent saves.
/// Absent ≡ no saved default; clients fall back to their own built-in
/// default.
const KEY_VIEW: &str = "view";
const KEY_CREATED_AT: &str = "created_at";
/// Optional attribution register: the account id of whoever created the
/// item (`spec/data-model.md` "Item"). Written only when the writing
/// `Doc` has an author set; absent on anonymous / local-only writes and
/// on every item from before the register existed.
const KEY_CREATED_BY: &str = "created_by";
/// Optional assignee: the account id of the one member the item is
/// assigned to (`spec/sharing-plan.md` "Assignment"). Absent ≡
/// unassigned; the mutation deletes the key when cleared. A plain LWW
/// string register, self-asserted like `created_by`: the core cannot
/// see the member list, so it stores whatever id a member writes.
const KEY_ASSIGNEE: &str = "assignee";
/// Longest account id `set_item_assignee` accepts.
const MAX_ASSIGNEE_LEN: usize = 128;
/// Reflection stamp: set on each entry into Done; never cleared, so it
/// survives later binning and un-doing. View sorts use the workflow
/// register's `at`, not this.
const KEY_DONE_AT: &str = "done_at";
/// Bin mask: present ≡ binned (masking the workflow register); absent ≡
/// not binned. Restore deletes the key.
const KEY_BINNED_AT: &str = "binned_at";
/// Unix millis the item last deliberately arrived in Inbox
/// (`spec/inbox-plan.md` "The `inbox_at` register"): stamped by a move
/// into Inbox and by `delete_list`, never by capture (absent ≡
/// `created_at`). Inbox's queue key; ignored while the item is in any
/// other list. Plain LWW register.
const KEY_INBOX_AT: &str = "inbox_at";
/// ListMeta archive timestamp (`spec/data-model.md` "Archived lists").
/// Absent ≡ active; present ≡ archived. Written by `set_list_archived`;
/// unarchiving deletes the key. Metadata-only — archiving never touches
/// items, order containers, lifecycle, or Focus.
const KEY_ARCHIVED_AT: &str = "archived_at";
/// ListMeta parent register (`spec/nested-lists-plan.md`): the id of
/// another list in this doc that the row is shown under in the sidebar,
/// one level deep. Absent ≡ top level. Read only through
/// [`resolve_list_parents`]: a value that breaks a rule is kept as
/// written and ignored, never repaired by a read.
const KEY_PARENT: &str = "parent";
/// The reserved `inbox` (Inbox) list's saved default view. Inbox has no
/// ListMeta row, so its `KEY_VIEW` equivalent lives on the doc-level
/// settings map — same encoding, same absent ≡ no-default semantics.
const KEY_INBOX_VIEW: &str = "inbox_view";
/// The doc's user-facing name (`spec/sharing-plan.md`). Lives on the
/// doc-level settings map so it travels with the doc to every member;
/// the server never sees it. Absent ≡ unnamed (clients fall back to a
/// built-in label). The Home doc is never named: clients label it
/// "Personal" regardless of this key.
const KEY_DOC_NAME: &str = "doc_name";
/// Doc ids hidden from the merged calendar lens, as a plain list of
/// strings. A *personal* cross-doc preference: only ever read on the
/// account's Home doc, which syncs across its devices and is never
/// shared. Absent / empty ≡ every doc shown. Unknown ids (a doc the
/// account left) are harmless and dropped on the next toggle.
const KEY_CALENDAR_HIDDEN_DOCS: &str = "calendar_hidden_docs";
/// Batch lifecycle mutations at/above this many ids stop emitting
/// surgical per-item events and fall back to one whole-doc rebuild +
/// diff. Matches the web store's coarse-projection threshold so both
/// layers flip regimes together.
const BULK_LIFECYCLE_EVENT_THRESHOLD: usize = 64;
/// Captured operations touching at least this many items abandon per-item
/// diff translation for the whole-doc resync fallback — one O(doc) pass
/// beats per-item projection syncs for bulk imports or undo steps.
const DIFF_TRANSLATE_MAX_DIRTY: usize = 64;

/// One step of a plain-text delta over an item's notes, in the Quill
/// delta shape (`spec/notes-plan.md` "Editor bindings"). Positions and
/// counts are **UTF-16 code units**, the unit browser editors count in;
/// the core converts to Loro's Unicode-scalar indices internally so no
/// client ever handles the unit question. Serialises as
/// `{"retain": n}` / `{"insert": "s"}` / `{"delete": n}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum NotesDeltaOp {
    Retain { retain: usize },
    Insert { insert: String },
    Delete { delete: usize },
}

/// What [`Doc::delete_list`] does with the list's items
/// (`spec/inbox-plan.md`). Both relocate every item to Inbox.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum DeleteListMode {
    /// Items keep their lifecycle: open ones land open in Inbox.
    #[default]
    ToInbox,
    /// Open items are binned as well; done and cancelled ones land
    /// closed in Inbox, and binned ones stay binned.
    ToBin,
}

#[derive(Debug, thiserror::Error)]
pub enum DocError {
    #[error("loro: {0}")]
    Loro(String),
    #[error("item not found: {0}")]
    ItemNotFound(String),
    #[error("list not found: {0}")]
    ListNotFound(String),
    #[error("can't delete the built-in list `{0}`")]
    CannotDeleteBuiltin(String),
    #[error("can't move the built-in list `{0}`")]
    CannotMoveBuiltin(String),
    #[error("can't rename the built-in list `{0}`")]
    CannotRenameBuiltin(String),
    #[error("item is not in the bin")]
    NotBinned,
    #[error("invalid input: {0}")]
    Invalid(String),
    #[error("crypto: {0}")]
    Crypto(#[from] crate::crypto::CryptoError),
    #[error("persistence decode: {0}")]
    Persistence(#[from] rmp_serde::decode::Error),
    #[error("persistence encode: {0}")]
    PersistenceEncode(#[from] rmp_serde::encode::Error),
}

impl From<loro::LoroError> for DocError {
    fn from(e: loro::LoroError) -> Self {
        DocError::Loro(e.to_string())
    }
}

impl From<loro::LoroEncodeError> for DocError {
    fn from(e: loro::LoroEncodeError) -> Self {
        DocError::Loro(e.to_string())
    }
}

/// Workflow state held by the atomic `lifecycle` register
/// (`spec/data-model.md` "Lifecycle"): a four-step open ladder plus two
/// terminal (*closed*) states, Done and Cancelled. Bin is **not** a
/// workflow state — it is the orthogonal `binned_at` mask.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum WorkflowState {
    Backlog = 0,
    Todo = 1,
    InProgress = 2,
    Review = 3,
    Done = 4,
    Cancelled = 5,
}

impl WorkflowState {
    /// The register's stored integer code.
    pub fn code(self) -> i64 {
        self as i64
    }

    /// Decode a stored register code. An unrecognized code (a newer
    /// client's state) reads as `None`; the caller degrades to Backlog.
    pub fn from_code(code: i64) -> Option<WorkflowState> {
        match code {
            0 => Some(WorkflowState::Backlog),
            1 => Some(WorkflowState::Todo),
            2 => Some(WorkflowState::InProgress),
            3 => Some(WorkflowState::Review),
            4 => Some(WorkflowState::Done),
            5 => Some(WorkflowState::Cancelled),
            _ => None,
        }
    }

    /// Canonical export / event name (`spec/data-model.md` "Workflow
    /// register — the v2 → v3 break").
    pub fn name(self) -> &'static str {
        match self {
            WorkflowState::Backlog => "backlog",
            WorkflowState::Todo => "todo",
            WorkflowState::InProgress => "in_progress",
            WorkflowState::Review => "review",
            WorkflowState::Done => "done",
            WorkflowState::Cancelled => "cancelled",
        }
    }

    /// Inverse of [`name`](Self::name).
    pub fn parse_name(s: &str) -> Option<WorkflowState> {
        match s {
            "backlog" => Some(WorkflowState::Backlog),
            "todo" => Some(WorkflowState::Todo),
            "in_progress" => Some(WorkflowState::InProgress),
            "review" => Some(WorkflowState::Review),
            "done" => Some(WorkflowState::Done),
            "cancelled" => Some(WorkflowState::Cancelled),
            _ => None,
        }
    }

    /// Open = Backlog | Todo | In Progress | Review. The four open states
    /// share each list's single manual order.
    pub fn is_open(self) -> bool {
        self <= WorkflowState::Review
    }

    /// Closed = Done | Cancelled: the two terminal states. Closed items
    /// leave the list order projection and render in the Done view.
    pub fn is_closed(self) -> bool {
        !self.is_open()
    }
}

/// API-level resolved lifecycle of an item (`spec/data-model.md`): the
/// workflow register's state, or `Binned` while the `binned_at` mask is
/// present. This is the target vocabulary of `set_item_lifecycle`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ItemLifecycle {
    Backlog,
    Todo,
    InProgress,
    Review,
    Done,
    Cancelled,
    Binned,
}

impl From<WorkflowState> for ItemLifecycle {
    fn from(s: WorkflowState) -> Self {
        match s {
            WorkflowState::Backlog => ItemLifecycle::Backlog,
            WorkflowState::Todo => ItemLifecycle::Todo,
            WorkflowState::InProgress => ItemLifecycle::InProgress,
            WorkflowState::Review => ItemLifecycle::Review,
            WorkflowState::Done => ItemLifecycle::Done,
            WorkflowState::Cancelled => ItemLifecycle::Cancelled,
        }
    }
}

impl ItemLifecycle {
    /// Wire / display name: the workflow state's name, or `"binned"`.
    pub fn name(self) -> &'static str {
        match self.workflow_state() {
            Some(s) => s.name(),
            None => "binned",
        }
    }

    /// The workflow state this lifecycle names, or `None` for `Binned`
    /// (which is the mask, not a register state).
    pub fn workflow_state(self) -> Option<WorkflowState> {
        match self {
            ItemLifecycle::Backlog => Some(WorkflowState::Backlog),
            ItemLifecycle::Todo => Some(WorkflowState::Todo),
            ItemLifecycle::InProgress => Some(WorkflowState::InProgress),
            ItemLifecycle::Review => Some(WorkflowState::Review),
            ItemLifecycle::Done => Some(WorkflowState::Done),
            ItemLifecycle::Cancelled => Some(WorkflowState::Cancelled),
            ItemLifecycle::Binned => None,
        }
    }
}

/// Stable view of a single item, surfaced to clients (CLI list, fingerprint).
/// `state`/`lifecycle_at` mirror the workflow register (with the
/// absent-register fallback `[Backlog, created_at]` already applied);
/// `binned_at` is the orthogonal bin mask; `started_at`/`done_at` are the
/// reflection stamps. `list_id` is derived from the atomic `location`
/// register.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ItemView {
    pub id: String,
    pub text: String,
    pub notes: String,
    pub list_id: String,
    /// Workflow register state (`spec/data-model.md` "Lifecycle").
    /// Masked by `binned_at` when that is present — see
    /// [`lifecycle`](Self::lifecycle) for the resolved value.
    pub state: WorkflowState,
    /// Unix millis the register's state was entered; `created_at` when
    /// the register is absent.
    pub lifecycle_at: i64,
    /// The open lane a closed item left (Todo, In Progress or Review),
    /// which un-done returns it to. `None` for an open item, and for a
    /// closed one that left Backlog or was closed before the register
    /// carried this: both un-done into Backlog.
    pub from_state: Option<WorkflowState>,
    /// Optional planned date — `YYYY-MM-DD` (all-day) or
    /// `YYYY-MM-DDTHH:MM` (timed), as wall time on this device. `None` ≡
    /// unset. A floating value is the register's string; a fixed one
    /// (`when_zoned`) is re-expressed in the device's zone, so every
    /// value here has the floating shape and sorts by plain string
    /// compare. Device-dependent: never write it back or hash it, use
    /// [`when_stored`](Self::when_stored).
    pub when: Option<String>,
    /// The register's value when it is fixed to a zone
    /// (`YYYY-MM-DDTHH:MM[Zone]`, `spec/calendar-plan.md` "Fixed
    /// instants"); `None` for a floating or unset `when`.
    pub when_zoned: Option<String>,
    /// Pending date suggestion, `when`-shaped; `None` ≡ none pending.
    /// Meaningful only while `when` is unset.
    pub when_suggested: Option<String>,
    /// The item is an event (`spec/events-plan.md`): its `event` flag is
    /// set **and** it has a `when`. The effective value, never the bare
    /// register: a flag without a date reads `false`.
    pub event: bool,
    /// Optional duration in whole minutes, `1..=MAX_DURATION_MINUTES`.
    /// `None` ≡ unset. Only meaningful beside a timed `when`.
    pub duration: Option<u32>,
    /// Optional place (`spec/place-plan.md`). `None` ≡ unset.
    pub place: Option<Place>,
    pub created_at: i64,
    /// Account id of the item's creator, when the creating client knew
    /// it (`Doc::set_author`). `None` ≡ unattributed.
    pub created_by: Option<String>,
    /// Account id of the member the item is assigned to. `None` ≡
    /// unassigned. Not checked against the member list: an id that is
    /// no longer a member reads as it was written.
    pub assignee: Option<String>,
    /// Subtasks in their own order (`spec/subtasks.md`); empty ≡ none.
    pub subtasks: Vec<Subtask>,
    /// Attachments in `(created_at, id)` order, without their keys
    /// (`spec/attachments.md`); empty ≡ none.
    pub files: Vec<ItemFile>,
    /// Reflection stamp: first entry into In Progress (write-once).
    pub started_at: Option<i64>,
    /// Reflection stamp: last entry into Done; never cleared. The Done
    /// view sorts by `lifecycle_at`, not this.
    pub done_at: Option<i64>,
    pub binned_at: Option<i64>,
    /// Unix millis the item last deliberately arrived in Inbox; `None`
    /// reads as `created_at`. Inbox's queue key, meaningless elsewhere
    /// (`spec/inbox-plan.md`).
    pub inbox_at: Option<i64>,
}

impl ItemView {
    /// The `when` register as stored: the fixed form when it has a zone,
    /// else the floating value. What a copy, an export and the state
    /// hash carry; the same on every device.
    pub fn when_stored(&self) -> Option<&str> {
        self.when_zoned.as_deref().or(self.when.as_deref())
    }
    /// The IANA zone a fixed `when` is pinned to, as written; `None`
    /// when floating or unset.
    pub fn when_zone(&self) -> Option<&str> {
        self.when_zoned.as_deref().and_then(|w| zone::split(w).1)
    }
    /// Workflow register says Done (regardless of the bin mask).
    pub fn is_done(&self) -> bool {
        self.state == WorkflowState::Done
    }
    /// Workflow register says Cancelled (regardless of the bin mask).
    pub fn is_cancelled(&self) -> bool {
        self.state == WorkflowState::Cancelled
    }
    /// Workflow register is terminal (Done or Cancelled), regardless of
    /// the bin mask. The Done view shows closed, not-binned items.
    pub fn is_closed(&self) -> bool {
        self.state.is_closed()
    }
    pub fn is_binned(&self) -> bool {
        self.binned_at.is_some()
    }
    /// An event (`spec/events-plan.md`): flagged and dated. It happens
    /// rather than being done, so a past `when` has gone by instead of
    /// being overdue.
    pub fn is_event(&self) -> bool {
        self.event
    }
    /// Open: one of the four open workflow states and not binned.
    pub fn is_open(&self) -> bool {
        !self.is_binned() && self.state.is_open()
    }
    /// In its list's Open projection: open, and not a dated item of
    /// Inbox (Inbox holds what has no list and no date; a dated item
    /// with no list lives on the calendar, `spec/inbox-plan.md`). This,
    /// not [`is_open`](Self::is_open), is what a per-list view, a list
    /// count and every `open_index` are over.
    pub fn is_listed(&self) -> bool {
        self.is_open() && !(self.list_id == LIST_INBOX && self.when.is_some())
    }
    /// Resolved lifecycle: `Binned` while the mask is present, else the
    /// workflow register's state.
    pub fn lifecycle(&self) -> ItemLifecycle {
        if self.is_binned() {
            ItemLifecycle::Binned
        } else {
            self.state.into()
        }
    }
}

/// The five board lanes in left-to-right (ladder) order. Cancelled is not a
/// lane: cancelled items render in the Done lane (`spec/board.md`).
const ALL_LANES: [WorkflowState; 5] = [
    WorkflowState::Backlog,
    WorkflowState::Todo,
    WorkflowState::InProgress,
    WorkflowState::Review,
    WorkflowState::Done,
];

/// Which board lanes render (`spec/board.md` "Lane visibility"): a subset
/// of the five lanes, held as a bitmask over [`WorkflowState::code`].
/// Callers keep it non-empty — at least one lane always renders — and
/// [`DefaultView::encode`] treats an empty set as [`LaneSet::ALL`] rather
/// than write an unparseable register.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct LaneSet(u8);

impl LaneSet {
    pub const ALL: LaneSet = LaneSet(0b1_1111);
    pub const NONE: LaneSet = LaneSet(0);

    fn bit(state: WorkflowState) -> u8 {
        1 << state.code()
    }

    pub fn contains(self, state: WorkflowState) -> bool {
        self.0 & Self::bit(state) != 0
    }

    /// This set with `state` shown or hidden.
    pub fn with(self, state: WorkflowState, visible: bool) -> LaneSet {
        if visible {
            LaneSet(self.0 | Self::bit(state))
        } else {
            LaneSet(self.0 & !Self::bit(state))
        }
    }

    pub fn is_empty(self) -> bool {
        self.0 == 0
    }

    /// Visible lanes in ladder order.
    pub fn iter(self) -> impl Iterator<Item = WorkflowState> {
        ALL_LANES.into_iter().filter(move |s| self.contains(*s))
    }
}

impl FromIterator<WorkflowState> for LaneSet {
    fn from_iter<I: IntoIterator<Item = WorkflowState>>(iter: I) -> LaneSet {
        iter.into_iter()
            .fold(LaneSet::NONE, |set, s| set.with(s, true))
    }
}

/// A list's saved default view (`spec/board.md`): which lens a client
/// renders the list in when it has no local override of its own, and —
/// for the board lens — which lanes it shows.
///
/// Stored as a single encoded scalar string so a concurrent save on
/// another device replaces the whole view atomically (same rationale as
/// [`Location`]) rather than merging a mode from one device with a lane
/// set from another:
///
/// ```text
/// "list" | "board" | "board:" lane ("," lane)*
/// lane   = "backlog" | "todo" | "in_progress" | "review" | "done"
/// ```
///
/// The lane list names the *visible* lanes in ladder order; bare
/// `"board"` is the canonical form for all five. `lanes` is only
/// meaningful for the board lens; the list lens always encodes as bare
/// `"list"`. Unrecognized strings — an unknown lens, an unknown lane name,
/// an empty lane list — parse to `None` (treated as "no saved default"),
/// so a future client writing a form this build doesn't know about
/// degrades to the local default instead of rendering something wrong.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DefaultView {
    /// `true` ≡ the board lens, `false` ≡ the flat list view.
    pub board: bool,
    /// Visible board lanes. Always [`LaneSet::ALL`] for the list lens.
    pub lanes: LaneSet,
}

impl DefaultView {
    pub const LIST: DefaultView = DefaultView {
        board: false,
        lanes: LaneSet::ALL,
    };
    pub const BOARD: DefaultView = DefaultView {
        board: true,
        lanes: LaneSet::ALL,
    };

    pub fn encode(&self) -> String {
        if !self.board {
            return "list".to_string();
        }
        if self.lanes == LaneSet::ALL || self.lanes.is_empty() {
            return "board".to_string();
        }
        let names: Vec<&str> = self.lanes.iter().map(WorkflowState::name).collect();
        format!("board:{}", names.join(","))
    }

    pub fn parse(s: &str) -> Option<DefaultView> {
        match s {
            "list" => return Some(DefaultView::LIST),
            "board" => return Some(DefaultView::BOARD),
            _ => {}
        }
        let lanes = s.strip_prefix("board:")?;
        if lanes.is_empty() {
            return None;
        }
        let lanes: LaneSet = lanes
            .split(',')
            .map(WorkflowState::parse_name)
            .collect::<Option<LaneSet>>()?;
        Some(DefaultView { board: true, lanes })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListView {
    pub id: String,
    pub name: String,
    /// The user's chosen display icon (a literal emoji grapheme), or
    /// `None` when unset. Consumers render a built-in fallback for
    /// `None`. Reserved `inbox` (Inbox) has no ListMeta row, so it is
    /// always `None` here.
    pub icon: Option<String>,
    /// The list's saved default view, or `None` when the user has never
    /// saved one. Reserved `inbox` has no ListMeta row — its default
    /// lives on [`SettingsView::inbox_view`].
    pub default_view: Option<DefaultView>,
    /// Archive timestamp (`spec/data-model.md` "Archived lists"):
    /// `None` ≡ active, `Some(ts)` ≡ archived. Pure ListMeta metadata —
    /// items, ordering, and Focus are untouched by archiving.
    pub archived_at: Option<i64>,
    pub created_at: i64,
    /// The list this one is shown under in the sidebar, **resolved**
    /// (`spec/nested-lists-plan.md` "Projection"): `None` ≡ top level.
    /// Never the stored register as written; a dangling, cyclic,
    /// archived or too-deep parent reads as `None`. Only a list from
    /// [`Doc::all_lists`] (or [`Doc::get_list_meta`]) carries it; the
    /// projection needs every row.
    pub parent: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SettingsView {
    /// The reserved `inbox` (Inbox) list's saved default view. Inbox has
    /// no ListMeta row, so its default lives here rather than on
    /// [`ListView::default_view`]. `None` ≡ no saved default.
    pub inbox_view: Option<DefaultView>,
    /// The doc's name, trimmed, or `None` when unnamed. See
    /// `KEY_DOC_NAME`.
    pub doc_name: Option<String>,
    /// Doc ids hidden from the merged calendar (personal, Home doc
    /// only). Deduped, in insertion order. Empty ≡ every doc shown.
    pub calendar_hidden_docs: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JsonExport {
    pub version: u32,
    pub settings: ExportSettings,
    pub lists: Vec<ExportList>,
    pub items: Vec<ExportItem>,
    /// Focus lens membership (`spec/focus.md`): item ids in Focus order.
    /// Only visible refs are exported (bare local form — the cross-doc
    /// `doc_id:item_id` form never rides an export today). Skipped when
    /// empty so pre-focus dumps stay byte-identical.
    #[serde(skip_serializing_if = "Vec::is_empty", default)]
    pub focus: Vec<String>,
}

/// Counts surfaced to the UI after a successful `import_json`.
/// `items_skipped` is always 0 since 2026-12-09: it counted entries
/// dropped for an empty `text`, which is now an untitled item and is
/// imported; the field stays for the summary's shape. `lists_existing` / `items_existing`
/// count rows whose id was already present and were therefore left
/// untouched (the skip-on-match rule, `spec/data-model.md` "JSON
/// export / import").
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportSummary {
    pub lists_added: usize,
    pub items_added: usize,
    pub items_skipped: usize,
    /// Focus refs re-established for imported items (`spec/focus.md`).
    pub focus_added: usize,
    /// User lists matched by id to one already in the doc and skipped.
    #[serde(default)]
    pub lists_existing: usize,
    /// Items matched by id to one already in the doc and skipped.
    #[serde(default)]
    pub items_existing: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExportSettings {
    /// Inbox's saved default view in its encoded form (`"list"`,
    /// `"board"`, `"board:<lanes>"` — see [`DefaultView`]). Skipped when
    /// unset so pre-default-view dumps stay byte-identical.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub inbox_view: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExportList {
    /// The list's id. A well-formed id (`[0-9a-f]{32}`, the uuid-v7
    /// grammar) is **preserved** on import, which is what lets a
    /// re-import find the list it created and skip it. Missing, blank or
    /// malformed (a hand-written file) means a fresh id is minted and the
    /// row can never match; items still reach it through `list_id`.
    #[serde(default)]
    pub id: String,
    pub name: String,
    /// The list's display icon (a literal emoji grapheme). Skipped when
    /// unset so pre-icon dumps stay byte-identical; the reserved Inbox
    /// carries no icon.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub icon: Option<String>,
    /// The list's saved default view in its encoded form (`"list"`,
    /// `"board"`, `"board:<lanes>"` — see [`DefaultView`]). Skipped when
    /// unset so pre-default-view dumps stay byte-identical. The reserved
    /// Inbox entry carries none; its default rides on
    /// [`ExportSettings::inbox_view`].
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub view: Option<String>,
    /// Archive timestamp (`spec/data-model.md` "Archived lists").
    /// Skipped when unset so pre-archive dumps stay byte-identical;
    /// old exports without the field import as active.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub archived_at: Option<i64>,
    pub created_at: Option<i64>,
    pub builtin: bool,
    /// The id of the list this one is shown under, resolved
    /// (`spec/nested-lists-plan.md`). Skipped when top level so
    /// pre-nesting dumps stay byte-identical. On import it is written
    /// only for a list the import adds, mapped like an item's `listId`.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub parent: Option<String>,
}

/// The workflow register in export form (`spec/data-model.md` "Workflow
/// register"): the state as a name plus the unix millis it was entered.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExportLifecycle {
    /// `"backlog" | "todo" | "in_progress" | "review" | "done" |
    /// "cancelled"`. An unrecognized name in a hand-edited export
    /// degrades to Backlog on import.
    pub state: String,
    pub at: i64,
    /// The open lane a closed item left, `"todo" | "in_progress" |
    /// "review"`; absent otherwise. Un-done returns the item there.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_state: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExportItem {
    /// The item's id, with the same preserve-or-mint rule as
    /// [`ExportList::id`]: well-formed ids survive import and an id
    /// already in the doc skips the row; anything else is minted fresh.
    #[serde(default)]
    pub id: String,
    pub text: String,
    pub notes: String,
    /// The source list's `id` as written in the same file (any string,
    /// not only well-formed ids). Missing, or naming a list the file
    /// doesn't carry, routes the item to `inbox`.
    #[serde(default)]
    pub list_id: String,
    /// Workflow register (`{state, at}`), emitted for every item.
    pub lifecycle: ExportLifecycle,
    /// Planned date (`YYYY-MM-DD` or `YYYY-MM-DDTHH:MM`). Skipped when
    /// unset so older dumps stay byte-identical.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub when: Option<String>,
    /// Pending date suggestion (`when`-shaped). Skipped when absent.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub when_suggested: Option<String>,
    /// The item is an event (`spec/events-plan.md`). Skipped when false
    /// so older dumps stay byte-identical.
    #[serde(skip_serializing_if = "std::ops::Not::not", default)]
    pub event: bool,
    /// Duration in whole minutes. Skipped when unset so older dumps stay
    /// byte-identical.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub duration: Option<u32>,
    /// Place (`{label, lat?, lon?, address?, ref?}`). Skipped when unset
    /// so older dumps stay byte-identical.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub place: Option<Place>,
    pub created_at: i64,
    /// Creator's account id. Skipped when unset so older dumps stay
    /// byte-identical.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub created_by: Option<String>,
    /// Assignee's account id. Skipped when unset so older dumps stay
    /// byte-identical.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub assignee: Option<String>,
    /// Subtasks in order. Skipped when there are none so older dumps
    /// stay byte-identical.
    #[serde(skip_serializing_if = "Vec::is_empty", default)]
    pub subtasks: Vec<Subtask>,
    /// Attachments (see [`ExportFile`]). Skipped when there are none so
    /// older dumps stay byte-identical.
    #[serde(skip_serializing_if = "Vec::is_empty", default)]
    pub files: Vec<ExportFile>,
    /// Reflection stamp (first entry into In Progress). Skipped when
    /// unset; v2 exports never carry it.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub started_at: Option<i64>,
    /// In a v3 export: the `done_at` reflection stamp. In a v2 export:
    /// done-as-state — mapped to register `[Done, done_at]` on import.
    pub done_at: Option<i64>,
    pub binned_at: Option<i64>,
    /// The `inbox_at` register (`spec/inbox-plan.md`): Inbox's queue
    /// key. Skipped when unset so older dumps stay byte-identical.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub inbox_at: Option<i64>,
}

// ---------- location / order-entry encoding ----------

/// Atomic item placement: which list an item is in, and which order
/// entry is the canonical one for it. Encoded as a single scalar string
/// (`"<list_id>:<placement_id>"`) so both halves are written in one
/// register op — no independently-mergeable sub-fields to conflict.
/// `:` is reserved: ids are uuid-v7 hex. Inbox
/// writes no location; an older doc's `inbox:<placement>` still parses
/// and reads as Inbox.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Location {
    list_id: String,
    placement_id: String,
}

impl Location {
    fn encode(&self) -> String {
        format!("{}:{}", self.list_id, self.placement_id)
    }
    fn parse(s: &str) -> Option<Location> {
        let (list_id, placement_id) = s.split_once(':')?;
        if list_id.is_empty() {
            return None;
        }
        Some(Location {
            list_id: list_id.to_string(),
            placement_id: placement_id.to_string(),
        })
    }
}

/// One element of an `order/<list-id>` container:
/// `"<item_id>:<placement_id>"`.
#[derive(Debug, Clone, PartialEq, Eq)]
struct OrderEntry {
    item_id: String,
    placement_id: String,
}

impl OrderEntry {
    fn encode(&self) -> String {
        format!("{}:{}", self.item_id, self.placement_id)
    }
    fn parse(s: &str) -> Option<OrderEntry> {
        let (item_id, placement_id) = s.split_once(':')?;
        if item_id.is_empty() {
            return None;
        }
        Some(OrderEntry {
            item_id: item_id.to_string(),
            placement_id: placement_id.to_string(),
        })
    }
}

/// A fresh placement id for an item landing in `list_id`: none for
/// Inbox, which has no location (and so matches what `item_meta` reads
/// back for a missing key).
fn new_placement(list_id: &str) -> String {
    if list_id == LIST_INBOX {
        String::new()
    } else {
        new_id()
    }
}

/// Write where an item is: `"<list_id>:<placement>"` for a list, or for
/// Inbox no `location` at all (the key deleted when present).
fn write_location(map: &LoroMap, list_id: &str, placement: &str) -> Result<(), DocError> {
    if list_id == LIST_INBOX {
        if map.get(KEY_LOCATION).is_some() {
            map.delete(KEY_LOCATION)?;
        }
        return Ok(());
    }
    let location = Location {
        list_id: list_id.to_string(),
        placement_id: placement.to_string(),
    };
    map.insert(KEY_LOCATION, location.encode().as_str())?;
    Ok(())
}

fn order_root_name(list_id: &str) -> String {
    format!("{ORDER_PREFIX}{list_id}")
}

/// One element of the reserved `focus` container (`spec/focus.md`).
/// Encoded as a scalar string: bare `"<item_id>"` for a local-doc ref
/// (the only form the emitter writes today), or `"<doc_id>:<item_id>"`
/// for a cross-doc ref. Split on the **first** `:`; uuid-hex components
/// mean `:` never collides. A colon-less string is a local ref.
///
/// A foreign ref names an item in another doc the account can open
/// (`spec/sharing-plan.md`). This doc cannot resolve it: the host layer
/// that holds every open doc does, and it alone decides when a foreign
/// ref is dead (item closed, binned, missing, or the doc left) and
/// prunes it through [`Doc::remove_from_focus_many`]. Core therefore
/// **keeps** well-formed foreign refs through every sweep and surfaces
/// them in order via [`Doc::focus_entries`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FocusRef {
    /// `None` ≡ this doc. `Some(doc_id)` is a foreign ref.
    pub doc_id: Option<String>,
    pub item_id: String,
}

impl FocusRef {
    fn local(item_id: &str) -> FocusRef {
        FocusRef {
            doc_id: None,
            item_id: item_id.to_string(),
        }
    }
    fn foreign(doc_id: &str, item_id: &str) -> FocusRef {
        FocusRef {
            doc_id: Some(doc_id.to_string()),
            item_id: item_id.to_string(),
        }
    }
    fn encode(&self) -> String {
        match &self.doc_id {
            Some(d) => format!("{d}:{}", self.item_id),
            None => self.item_id.clone(),
        }
    }
    fn parse(s: &str) -> Option<FocusRef> {
        if s.is_empty() {
            return None;
        }
        match s.split_once(':') {
            Some((doc_id, item_id)) => {
                if doc_id.is_empty() || item_id.is_empty() {
                    return None;
                }
                Some(FocusRef {
                    doc_id: Some(doc_id.to_string()),
                    item_id: item_id.to_string(),
                })
            }
            None => Some(FocusRef {
                doc_id: None,
                item_id: s.to_string(),
            }),
        }
    }
    fn is_local(&self) -> bool {
        self.doc_id.is_none()
    }
}

/// Classification of the current `focus` container against the item
/// index: which raw slots are live entries (a local ref to an Open
/// item, or any well-formed foreign ref — the first for each item id),
/// and which are dead garbage (unparseable, local-but-missing,
/// local-but-non-open, or a later duplicate of an item already listed)
/// to be swept.
struct FocusScan {
    /// Raw encoded elements in container order.
    raw: Vec<String>,
    /// Live entries in container order, deduped by item id (first wins).
    /// After a sweep the container holds exactly these, in this order,
    /// so an index into `entries` is a raw index.
    entries: Vec<FocusRef>,
    /// Raw indices that are dead garbage, ascending.
    dead_idx: Vec<usize>,
}

impl FocusScan {
    /// Item ids of the local entries — the Focus lens this doc can
    /// render on its own.
    fn visible_item_ids(&self) -> Vec<String> {
        self.entries
            .iter()
            .filter(|r| r.is_local())
            .map(|r| r.item_id.clone())
            .collect()
    }
    fn position(&self, item_id: &str) -> Option<usize> {
        self.entries.iter().position(|r| r.item_id == item_id)
    }
    fn contains(&self, item_id: &str) -> bool {
        self.position(item_id).is_some()
    }
}

// ---------- disposable projection index ----------

/// Per-item slice of the state the projection needs, mirrored in
/// memory so per-mutation work never touches Loro containers beyond
/// the mutation itself.
#[derive(Debug, Clone, PartialEq, Eq)]
struct ItemMeta {
    /// The list the item projects into: `located_in`, or `inbox` when
    /// that list has no ListMeta row (an orphan, `spec/inbox-plan.md`
    /// "Membership"). Every membership map is keyed by this.
    list_id: String,
    /// The list id the `location` register names, verbatim.
    located_in: String,
    placement_id: String,
    /// Lifecycle-open (not closed, not binned). Focus reads this.
    open: bool,
    /// An effective event ([`is_event`]). Not read by ordering; kept
    /// so a remote frame's flip can be told from the metas.
    event: bool,
    /// Has a `when`. A dated item of Inbox is in no Open projection.
    dated: bool,
    created_at: i64,
    /// The `inbox_at` register: Inbox's queue key while the item is in
    /// Inbox, ignored elsewhere.
    inbox_at: Option<i64>,
}

impl ItemMeta {
    /// In its list's Open projection: open, and not a dated item of
    /// Inbox. Every ordering structure (`open_members`, `open_by_list`,
    /// `open_visible_counts`) is over this, not `open`. Only Inbox
    /// differs from `open`, and Inbox has no order entries.
    fn listed(&self) -> bool {
        self.open && !(self.dated && self.list_id == LIST_INBOX)
    }

    /// Inbox's queue sort key (`spec/inbox-plan.md` "Order"):
    /// `(inbox_at ?? created_at, created_at)`, then the id.
    fn queue_key(&self) -> (i64, i64) {
        crate::inbox::key(self.inbox_at, self.created_at)
    }
}

/// A remote / undo frame brought an item into its list's Open
/// projection by clearing its date alone (an Inbox item): no list
/// change and no lifecycle write to report the entry instead.
fn entered_by_date(old: Option<&ItemMeta>, new: &ItemMeta, keys: &HashSet<String>) -> bool {
    old.is_some_and(|o| !o.listed() && o.dated && o.list_id == new.list_id)
        && new.listed()
        && !new.dated
        && !(keys.contains(KEY_LIFECYCLE) || keys.contains(KEY_BINNED_AT))
}

/// The list an item located in `located_in` projects into, given the
/// live ListMeta ids: itself when reserved or live, else `inbox`.
fn effective_list(live: &HashSet<String>, located_in: &str) -> String {
    if is_reserved_list(located_in) || live.contains(located_in) {
        located_in.to_string()
    } else {
        LIST_INBOX.to_string()
    }
}

/// Resolution of a target index against a list's projection — the raw
/// container position to write at, and (when exact) the open splice
/// position. See [`ProjectionIndex::plan_target`].
struct TargetPlan {
    raw_pos: usize,
    open_pos: Option<usize>,
}

/// Disposable in-memory mirror of everything ordering-related.
/// Maintained incrementally by local mutations, surgically by remote
/// diff translation, and rebuilt wholesale from the doc on boot or
/// fallback. Never persisted.
#[derive(Default)]
struct ProjectionIndex {
    /// item id → location/lifecycle slice.
    meta: HashMap<String, ItemMeta>,
    /// list id → item ids located there (authoritative membership, all
    /// lifecycles). Walked only by the all-lifecycle `resolved` order
    /// (hidden-item placement, list delete, whole-doc iteration).
    members: HashMap<String, HashSet<String>>,
    /// list id → the open subset of `members`. The open projection's
    /// fallback tail and its fast-path gate read this, never `members`,
    /// so closed items cost the open projection nothing whether or not
    /// they still hold an order entry (`reconcile_with` sweeps old
    /// ones). Lists with no open items carry no key.
    open_members: HashMap<String, HashSet<String>>,
    /// list id → positional mirror of `order/<list-id>`. `None` slots
    /// keep unparseable entries position-aligned with the container.
    raw_orders: HashMap<String, Vec<Option<OrderEntry>>>,
    /// list id → open projection (visible entries filtered to open
    /// items, then the deterministic fallback tail). Lists with no open
    /// items carry no key.
    open_by_list: HashMap<String, Vec<String>>,
    /// list id → number of visible entries in that list's order
    /// container whose item is **open**. `open_members(list).len() ==
    /// open_visible` ⟺ no open item sits in the fallback tail — the
    /// precondition for the O(open) splice fast paths; anything
    /// tail-adjacent falls back to a full `refresh_open` walk. Closed
    /// items are deliberately outside this accounting: a swept Done
    /// entry must not demote its list to the walk path. Lists with
    /// zero open visible entries carry no key.
    open_visible_counts: HashMap<String, usize>,
    /// Ids of every ListMeta row (active and archived). An item located
    /// in a list id outside this set is an orphan and projects into
    /// Inbox (`spec/inbox-plan.md` "Membership").
    live_lists: HashSet<String>,
}

impl ProjectionIndex {
    /// Set `meta.list_id` from `meta.located_in` against the live lists.
    fn resolve(&self, mut meta: ItemMeta) -> ItemMeta {
        meta.list_id = effective_list(&self.live_lists, &meta.located_in);
        meta
    }

    /// Order of two items in `list_id`'s fallback tail. Inbox is a
    /// queue, every item of it is "tail", sorted by the queue key;
    /// other lists sort their tail by `(created_at, id)`.
    fn tail_cmp(&self, list_id: &str, a: &str, b: &str) -> std::cmp::Ordering {
        let (ma, mb) = (&self.meta[a], &self.meta[b]);
        if list_id == LIST_INBOX {
            ma.queue_key().cmp(&mb.queue_key()).then_with(|| a.cmp(b))
        } else {
            ma.created_at.cmp(&mb.created_at).then_with(|| a.cmp(b))
        }
    }

    /// Visible entry ids of `list_id` in container order (all lifecyclees,
    /// duplicate-guarded), borrowed — plus the visible set for the tail
    /// computation. An entry is visible iff its item exists, its
    /// placement matches the item's authoritative location, and no
    /// earlier entry already claimed the item.
    fn visible_ids<'a>(&'a self, list_id: &str) -> (Vec<&'a str>, HashSet<&'a str>) {
        let mut out = Vec::new();
        let mut seen = HashSet::new();
        // Inbox has no manual order: `order/inbox` is dead and never
        // loaded, so every Inbox item sorts in the tail.
        if list_id == LIST_INBOX {
            return (out, seen);
        }
        for entry in self
            .raw_orders
            .get(list_id)
            .map(Vec::as_slice)
            .unwrap_or(&[])
            .iter()
            .flatten()
        {
            let Some(m) = self.meta.get(&entry.item_id) else {
                continue;
            };
            if m.list_id == list_id
                && m.placement_id == entry.placement_id
                && seen.insert(entry.item_id.as_str())
            {
                out.push(entry.item_id.as_str());
            }
        }
        (out, seen)
    }

    /// Fallback tail: items located in `list_id` with no visible entry,
    /// sorted by `(created_at, id)` so replicas agree.
    fn tail<'a>(&'a self, list_id: &str, seen: &HashSet<&str>) -> Vec<&'a str> {
        let mut tail: Vec<&'a str> = self
            .members
            .get(list_id)
            .into_iter()
            .flatten()
            .filter(|id| !seen.contains(id.as_str()))
            .map(String::as_str)
            .collect();
        tail.sort_by(|a, b| self.tail_cmp(list_id, a, b));
        tail
    }

    /// The open projection's fallback tail: open items located in
    /// `list_id` with no visible entry, in the same `(created_at, id)`
    /// order as [`tail`](Self::tail) — the open filter of that tail,
    /// computed over `open_members` so the walk is O(open), not
    /// O(lifetime).
    fn open_tail<'a>(&'a self, list_id: &str, seen: &HashSet<&str>) -> Vec<&'a str> {
        let mut tail: Vec<&'a str> = self
            .open_members
            .get(list_id)
            .into_iter()
            .flatten()
            .filter(|id| !seen.contains(id.as_str()))
            .map(String::as_str)
            .collect();
        tail.sort_by(|a, b| self.tail_cmp(list_id, a, b));
        tail
    }

    /// Resolved order of one list — visible entries in container order,
    /// then the fallback tail; all lifecyclees. Pure — reads only the
    /// in-memory mirrors.
    fn resolved(&self, list_id: &str) -> Vec<String> {
        let (mut ids, seen) = self.visible_ids(list_id);
        ids.extend(self.tail(list_id, &seen));
        ids.into_iter().map(str::to_string).collect()
    }

    /// [`resolved`](Self::resolved) narrowed to the items `keep`
    /// passes, in the same order. The filter runs on the metas, before
    /// an id is cloned or the tail sorted, so a read of the few open
    /// items of a long history costs the walk and nothing per closed
    /// item.
    fn resolved_where(
        &self,
        list_id: &str,
        keep: impl Fn(&str, &ItemMeta) -> bool,
    ) -> Vec<String> {
        let pass = |id: &str| self.meta.get(id).is_some_and(|m| keep(id, m));
        let (ids, seen) = self.visible_ids(list_id);
        let mut out: Vec<&str> = ids.into_iter().filter(|id| pass(id)).collect();
        let mut tail: Vec<&str> = self
            .members
            .get(list_id)
            .into_iter()
            .flatten()
            .map(String::as_str)
            .filter(|id| !seen.contains(id) && pass(id))
            .collect();
        tail.sort_by(|a, b| self.tail_cmp(list_id, a, b));
        out.extend(tail);
        out.into_iter().map(str::to_string).collect()
    }

    /// Recompute and store `list_id`'s open projection (and open
    /// visible count); returns the projection. One walk over the
    /// entries plus one over the open members; only the open ids are
    /// cloned, so a 13k-lifetime list with 200 open items allocates 200
    /// strings, not 2×13k.
    fn refresh_open(&mut self, list_id: &str) -> Vec<String> {
        let (open, visible) = {
            let (ids, seen) = self.visible_ids(list_id);
            let is_open = |id: &str| self.meta.get(id).is_some_and(|m| m.listed());
            let mut open: Vec<String> = ids
                .into_iter()
                .filter(|id| is_open(id))
                .map(str::to_string)
                .collect();
            let visible = open.len();
            open.extend(
                self.open_tail(list_id, &seen)
                    .into_iter()
                    .map(str::to_string),
            );
            (open, visible)
        };
        if visible == 0 {
            self.open_visible_counts.remove(list_id);
        } else {
            self.open_visible_counts
                .insert(list_id.to_string(), visible);
        }
        if open.is_empty() {
            self.open_by_list.remove(list_id);
        } else {
            self.open_by_list.insert(list_id.to_string(), open.clone());
        }
        open
    }

    /// True when every **open** item located in `list_id` is
    /// entry-backed — the open projection has no fallback tail, so
    /// append positions are exact without a walk. Closed items without
    /// an entry (swept, or lost) do not count against it.
    fn tail_is_empty(&self, list_id: &str) -> bool {
        let open = self
            .open_members
            .get(list_id)
            .map(HashSet::len)
            .unwrap_or(0);
        let visible = self.open_visible_counts.get(list_id).copied().unwrap_or(0);
        open == visible
    }

    /// Adjust the open-visible count. Callers pass a delta only for an
    /// entry whose item is open; a closed item's entry is never counted.
    fn bump_visible(&mut self, list_id: &str, delta: isize) {
        let cur = self.open_visible_counts.get(list_id).copied().unwrap_or(0) as isize;
        let next = (cur + delta).max(0) as usize;
        if next == 0 {
            self.open_visible_counts.remove(list_id);
        } else {
            self.open_visible_counts.insert(list_id.to_string(), next);
        }
    }

    /// Splice `id` into `list_id`'s open projection at `at`.
    fn splice_open_in(&mut self, list_id: &str, id: &str, at: usize) {
        let arr = self.open_by_list.entry(list_id.to_string()).or_default();
        arr.retain(|x| x != id);
        let at = at.min(arr.len());
        arr.insert(at, id.to_string());
    }

    /// Remove `id` from `list_id`'s open projection.
    fn splice_open_out(&mut self, list_id: &str, id: &str) {
        if let Some(arr) = self.open_by_list.get_mut(list_id) {
            arr.retain(|x| x != id);
            if arr.is_empty() {
                self.open_by_list.remove(list_id);
            }
        }
    }

    /// Resolve a caller's target index against `list_id`'s projection
    /// (open projection for open items, full resolved order for hidden
    /// ones), excluding `exclude` from the anchor count when the item
    /// is being re-placed within its own list.
    ///
    /// `open_pos` is the exact open splice position when it can be
    /// derived without a projection walk: `Some(target)` when the
    /// anchor's canonical entry resolved, `Some(usize::MAX)` (append —
    /// the splice clamps) when inserting past the end of a list with no
    /// fallback tail, and `None` when the caller must `refresh_open`
    /// after mutating (tail-adjacent cases). Hidden-item plans always
    /// carry `open_pos: Some(usize::MAX)` — the open array is untouched
    /// by hidden mutations, so no refresh is needed on their account.
    fn plan_target(
        &self,
        list_id: &str,
        target_index: usize,
        is_open: bool,
        exclude: Option<&str>,
    ) -> TargetPlan {
        let raw_len = self.raw_orders.get(list_id).map(Vec::len).unwrap_or(0);
        if !is_open {
            let seq = self.resolved(list_id);
            let anchor_index = match exclude.and_then(|e| seq.iter().position(|x| x == e)) {
                Some(c) if c <= target_index => target_index.saturating_add(1),
                _ => target_index,
            };
            let raw_pos = seq
                .get(anchor_index)
                .and_then(|a| self.canonical_raw_pos(list_id, a))
                .unwrap_or(raw_len);
            return TargetPlan {
                raw_pos,
                open_pos: Some(usize::MAX),
            };
        }
        static EMPTY: Vec<String> = Vec::new();
        let seq = self.open_by_list.get(list_id).unwrap_or(&EMPTY);
        let anchor_index = match exclude.and_then(|e| seq.iter().position(|x| x == e)) {
            Some(c) if c <= target_index => target_index.saturating_add(1),
            _ => target_index,
        };
        match seq.get(anchor_index) {
            Some(anchor) => match self.canonical_raw_pos(list_id, anchor) {
                // Inserting immediately before the anchor puts the item
                // at exactly `target_index` (the exclude-skip above is
                // what makes that hold for same-list re-placement too).
                Some(ap) => TargetPlan {
                    raw_pos: ap,
                    open_pos: Some(target_index),
                },
                // Anchor lives in the fallback tail — position within
                // the open projection needs a walk.
                None => TargetPlan {
                    raw_pos: raw_len,
                    open_pos: None,
                },
            },
            None => TargetPlan {
                raw_pos: raw_len,
                open_pos: if self.tail_is_empty(list_id) {
                    Some(usize::MAX)
                } else {
                    None
                },
            },
        }
    }

    /// Raw container position of the item's canonical (visible) entry.
    fn canonical_raw_pos(&self, list_id: &str, item_id: &str) -> Option<usize> {
        let m = self.meta.get(item_id)?;
        if m.list_id != list_id {
            return None;
        }
        self.raw_orders.get(list_id)?.iter().position(|e| {
            e.as_ref()
                .is_some_and(|e| e.item_id == item_id && e.placement_id == m.placement_id)
        })
    }

    /// Every raw position holding an entry for `item_id` in `list_id`
    /// (canonical, stale, and duplicates alike), ascending.
    fn entry_positions(&self, list_id: &str, item_id: &str) -> Vec<usize> {
        self.raw_orders
            .get(list_id)
            .map(Vec::as_slice)
            .unwrap_or(&[])
            .iter()
            .enumerate()
            .filter_map(|(i, e)| {
                e.as_ref()
                    .is_some_and(|e| e.item_id == item_id)
                    .then_some(i)
            })
            .collect()
    }

    fn set_meta(&mut self, id: &str, meta: ItemMeta) {
        if let Some(old) = self.meta.get(id) {
            if old.list_id != meta.list_id {
                Self::unset_member(&mut self.members, &old.list_id, id);
            }
            if old.listed() && (!meta.listed() || old.list_id != meta.list_id) {
                Self::unset_member(&mut self.open_members, &old.list_id, id);
            }
        }
        self.members
            .entry(meta.list_id.clone())
            .or_default()
            .insert(id.to_string());
        if meta.listed() {
            self.open_members
                .entry(meta.list_id.clone())
                .or_default()
                .insert(id.to_string());
        }
        self.meta.insert(id.to_string(), meta);
    }

    /// Set the lifecycle and date flags of an item already in the
    /// index, keeping `open_members` in step. Returns `(list_id,
    /// was_listed, listed)`.
    fn set_flags(
        &mut self,
        id: &str,
        open: bool,
        event: bool,
        dated: bool,
    ) -> Option<(String, bool, bool)> {
        let (list_id, was_open, open) = {
            let m = self.meta.get_mut(id)?;
            let was = m.listed();
            m.open = open;
            m.event = event;
            m.dated = dated;
            (m.list_id.clone(), was, m.listed())
        };
        if open && !was_open {
            self.open_members
                .entry(list_id.clone())
                .or_default()
                .insert(id.to_string());
        } else if !open && was_open {
            Self::unset_member(&mut self.open_members, &list_id, id);
        }
        Some((list_id, was_open, open))
    }

    fn unset_member(sets: &mut HashMap<String, HashSet<String>>, list_id: &str, id: &str) {
        if let Some(s) = sets.get_mut(list_id) {
            s.remove(id);
            if s.is_empty() {
                sets.remove(list_id);
            }
        }
    }

    fn remove_item(&mut self, id: &str) {
        if let Some(old) = self.meta.remove(id) {
            Self::unset_member(&mut self.members, &old.list_id, id);
            if old.listed() {
                Self::unset_member(&mut self.open_members, &old.list_id, id);
            }
        }
    }
}

// ---------- gated diff capture (remote import / undo translation) ----------

/// Owned copy of one Loro container diff captured while an import or
/// undo/redo operation is in progress. Ordinary local mutations emit
/// `AppEvent`s directly and are never captured.
enum CapturedDiff {
    /// Root `items` map changed: item containers appeared / vanished.
    ItemsRoot {
        upserted: Vec<String>,
        removed: Vec<String>,
    },
    /// One item's map changed; which keys were touched.
    ItemMap {
        container: ContainerID,
        keys: Vec<String>,
    },
    /// A text child of an item map changed (`notes`). Carries the Loro
    /// delta (Unicode-scalar units) so a subscribed editor can receive
    /// it as an `ItemNotesDelta`; the key is also treated as dirty on
    /// the item map so the whole-string event still fires.
    ItemText {
        container: ContainerID,
        key: String,
        delta: Vec<TextDelta>,
    },
    /// One `order/<list-id>` container changed (insert/delete/move).
    Order {
        list_id: String,
        ops: Vec<CapturedListItem>,
    },
    /// Root `lists` MovableList or one of its list maps changed. Lists
    /// are few, so translation just re-diffs them wholesale.
    Lists,
    /// Doc-level settings map changed.
    Settings,
    /// The `focus` container changed (`spec/focus.md`). Consumers
    /// re-derive the Focus projection; no positional translation needed.
    Focus,
    /// The `place_alerts` map changed (`spec/place-alerts.md`).
    PlaceAlerts,
    /// Root `files` map changed: the ids of the entries written or
    /// deleted (`spec/attachments.md`).
    Files { ids: Vec<String> },
    /// A diff shape we don't translate — forces the full-resync
    /// fallback for the frame.
    Opaque,
}

enum CapturedListItem {
    Retain(usize),
    Delete(usize),
    /// Inserted (or move-target) scalar entries. `None` for a
    /// non-string value, which we never produce — it lands as an
    /// unparseable (invisible) slot rather than aborting the frame.
    Insert(Vec<Option<String>>),
}

#[derive(Clone, Copy, Default, PartialEq, Eq)]
enum DiffCaptureMode {
    #[default]
    None,
    Import,
    Undo,
}

#[derive(Default)]
struct DiffCapture {
    mode: DiffCaptureMode,
    diffs: Vec<CapturedDiff>,
}

fn classify_captured_diff(
    target: &ContainerID,
    path: &[(ContainerID, Index)],
    diff: &LoroDiff,
) -> CapturedDiff {
    let root_name = |cid: &ContainerID| match cid {
        ContainerID::Root { name, .. } => Some(name.to_string()),
        ContainerID::Normal { .. } => None,
    };
    // A text child of an item map (`notes`). Loro realises a mergeable
    // child as a *root* container with a derived name, so the target
    // never says which item it belongs to; the event path does. Each
    // entry pairs a container with its index in its parent, so the
    // shape is `[(items, _), (item map, Key(id)), (text, Key(key))]`.
    // Translate to the item map dirty at that key; consumers re-read
    // the whole string from the view.
    if let LoroDiff::Text(delta) = diff {
        return match path {
            [(root, _), (item_map, _), (_, Index::Key(key))]
                if root_name(root).as_deref() == Some(ROOT_ITEMS) =>
            {
                CapturedDiff::ItemText {
                    container: item_map.clone(),
                    key: key.to_string(),
                    delta: delta.clone(),
                }
            }
            _ => CapturedDiff::Opaque,
        };
    }
    // The `subtasks` list of an item map: a mergeable child too, so the
    // same path shape as `notes`. Its nodes are plain values, so the
    // list diff is the only shape; consumers re-read the whole list.
    if let [(root, _), (item_map, _), (_, Index::Key(key)), ..] = path
        && root_name(root).as_deref() == Some(ROOT_ITEMS)
        && key.as_ref() == KEY_SUBTASKS
    {
        return CapturedDiff::ItemMap {
            container: item_map.clone(),
            keys: vec![KEY_SUBTASKS.to_string()],
        };
    }
    let path_root = path.first().map(|(cid, _)| cid);
    match root_name(target) {
        Some(name) if name == ROOT_ITEMS => {
            let LoroDiff::Map(m) = diff else {
                return CapturedDiff::Opaque;
            };
            let mut upserted = Vec::new();
            let mut removed = Vec::new();
            for (k, v) in m.updated.iter() {
                match v {
                    Some(_) => upserted.push(k.to_string()),
                    None => removed.push(k.to_string()),
                }
            }
            CapturedDiff::ItemsRoot { upserted, removed }
        }
        Some(name) if name == ROOT_LISTS => CapturedDiff::Lists,
        Some(name) if name == ROOT_SETTINGS => CapturedDiff::Settings,
        Some(name) if name == FOCUS_CONTAINER => CapturedDiff::Focus,
        Some(name) if name == PLACE_ALERTS_CONTAINER => CapturedDiff::PlaceAlerts,
        Some(name) if name == ROOT_FILES => match diff {
            LoroDiff::Map(m) => CapturedDiff::Files {
                ids: m.updated.keys().map(|k| k.to_string()).collect(),
            },
            _ => CapturedDiff::Opaque,
        },
        Some(name) => {
            let Some(list_id) = name.strip_prefix(ORDER_PREFIX) else {
                return CapturedDiff::Opaque;
            };
            let LoroDiff::List(items) = diff else {
                return CapturedDiff::Opaque;
            };
            CapturedDiff::Order {
                list_id: list_id.to_string(),
                ops: items
                    .iter()
                    .map(|it| match it {
                        ListDiffItem::Retain { retain } => CapturedListItem::Retain(*retain),
                        ListDiffItem::Delete { delete } => CapturedListItem::Delete(*delete),
                        ListDiffItem::Insert { insert, .. } => CapturedListItem::Insert(
                            insert
                                .iter()
                                .map(|v| match v {
                                    ValueOrContainer::Value(LoroValue::String(s)) => {
                                        Some(s.to_string())
                                    }
                                    _ => None,
                                })
                                .collect(),
                        ),
                    })
                    .collect(),
            }
        }
        None => {
            // Nested container: an item map or a list map. Route by the
            // root container at the head of its path.
            let Some(root) = path_root.and_then(root_name) else {
                return CapturedDiff::Opaque;
            };
            if root == ROOT_LISTS {
                return CapturedDiff::Lists;
            }
            if root != ROOT_ITEMS {
                return CapturedDiff::Opaque;
            }
            let LoroDiff::Map(m) = diff else {
                return CapturedDiff::Opaque;
            };
            CapturedDiff::ItemMap {
                container: target.clone(),
                keys: m.updated.keys().map(|k| k.to_string()).collect(),
            }
        }
    }
}

fn make_diff_subscriber(
    capture: Arc<Mutex<DiffCapture>>,
) -> Arc<dyn for<'a> Fn(DiffEvent<'a>) + Send + Sync> {
    Arc::new(move |e: DiffEvent<'_>| {
        // NOTE: Loro invokes subscribers re-entrantly from inside
        // import/commit — do not touch the doc here, only stash owned
        // data.
        let Ok(mut capture) = capture.lock() else {
            return;
        };
        let should_capture = matches!(
            (capture.mode, e.triggered_by),
            (DiffCaptureMode::Import, EventTriggerKind::Import)
                | (DiffCaptureMode::Undo, EventTriggerKind::Local)
        );
        if !should_capture {
            return;
        }
        for cd in &e.events {
            capture
                .diffs
                .push(classify_captured_diff(cd.target, cd.path, &cd.diff));
        }
    })
}

/// The op range a blob declares, read from its Loro header after
/// decryption and before import. `start` and `end` name only the
/// peers the blob holds ops of; a snapshot's `start` is empty.
#[derive(Debug, Clone)]
pub struct BlobRange {
    /// A Loro snapshot (loads on its own) rather than an updates blob.
    pub snapshot: bool,
    pub start: VersionVector,
    pub end: VersionVector,
}

pub struct Doc {
    inner: LoroDoc,
    last_persisted_vv: VersionVector,
    /// Domain-level change events. Mutation methods push directly;
    /// `apply_remote` does diff translation and pushes a batch. Drain
    /// via `pop_event` / `drain_events`. Wrapped in `Mutex` so mutation
    /// methods can stay `&self` (Loro's interior-mutability shape).
    events: Mutex<VecDeque<AppEvent>>,
    /// Per-session undo/redo. Bound to the local peer at construction;
    /// only records local commits. Remote ops imported by
    /// `apply_remote` carry origin `"remote"` and are filtered out by
    /// prefix — see `spec/sync-protocol.md` "Commit origin tagging".
    undo: Mutex<UndoManager>,
    /// Disposable projection index — see [`ProjectionIndex`]. Rebuilt
    /// from `inner` after boot replay / fallback and maintained
    /// incrementally otherwise.
    item_index: Mutex<ProjectionIndex>,
    /// Disposable mirror of the `files` container — see [`FileIndex`].
    /// Rebuilt with `item_index` and after every change to the
    /// container.
    file_index: Mutex<FileIndex>,
    /// Gated Loro diff capture used by remote import and undo/redo. The
    /// gate prevents ordinary local mutations from accumulating diffs;
    /// callers enable it only around the operation they will translate.
    diff_capture: Arc<Mutex<DiffCapture>>,
    /// Pre-change text of every item with a subscribed notes editor
    /// (`subscribe_notes`). Loro's text diffs count Unicode scalars and
    /// a delete carries only a count, so converting a remote delta to
    /// UTF-16 needs the text as it was before the change; this is it.
    /// Updated on every local delta and every translated remote delta.
    notes_shadows: Mutex<HashMap<String, String>>,
    /// Plaintext search index (`spec/search.md`). Kept current lazily: the
    /// event funnel marks touched ids dirty, the bulk paths mark it whole,
    /// and [`Doc::search`] reconciles against the doc before answering.
    search: Mutex<SearchIndex>,
    /// Root diff subscription feeding `diff_capture`. Dropping it
    /// unsubscribes, so it lives exactly as long as the doc.
    _diff_sub: Subscription,
    /// Who local writes are attributed to: the account id stamped into
    /// `created_by` on every item this handle creates. `None` (the
    /// default) writes no attribution — anonymous web sessions and
    /// local-only CLI profiles have no account. See [`Doc::set_author`].
    author: Option<String>,
    /// This is the account's personal workspace (Home): a fact about
    /// the account, not the doc's content, so the host says so at boot
    /// ([`Doc::set_personal`]). `false` until told.
    personal: bool,
}

/// Configure an UndoManager bound to `inner`, excluding remote-tagged
/// commits. Construct *after* any seeding/snapshot import so those
/// operations aren't eligible for undo.
fn make_undo_manager(inner: &LoroDoc) -> UndoManager {
    let mut um = UndoManager::new(inner);
    um.add_exclude_origin_prefix("remote");
    um.add_exclude_origin_prefix(NOTES_ORIGIN_PREFIX);
    um.add_exclude_origin_prefix(SWEEP_ORIGIN);
    um.add_exclude_origin_prefix(FILE_REMOVE_ORIGIN);
    um.add_exclude_origin_prefix(VIEW_ORIGIN);
    um
}

impl Doc {
    /// New doc with built-in state initialised. There are no persisted
    /// user-list seeds; only the virtual built-in `inbox` exists at
    /// first open. Device-2 bootstrap via snapshot bypasses this path
    /// entirely.
    pub fn new() -> Result<Self, DocError> {
        Self::new_inner(LoroDoc::new())
    }

    /// As [`new`](Self::new), but with an explicit Loro peer id instead
    /// of the default random one. The peer is set before builtin
    /// seeding (so any seeded op would carry it) and before the
    /// `UndoManager` binds to the local peer. The caller must guarantee
    /// single ownership of `peer` across live docs — see
    /// `spec/peer-id-plan.md`. `u64::MAX` is reserved by Loro.
    pub fn new_with_peer(peer: u64) -> Result<Self, DocError> {
        let inner = LoroDoc::new();
        inner.set_peer_id(peer)?;
        Self::new_inner(inner)
    }

    fn new_inner(inner: LoroDoc) -> Result<Self, DocError> {
        if seed_builtins(&inner)? {
            inner.commit();
        }
        let undo = Mutex::new(make_undo_manager(&inner));
        let item_index = Mutex::new(ProjectionIndex::default());
        let diff_capture = Arc::new(Mutex::new(DiffCapture::default()));
        let _diff_sub = inner.subscribe_root(make_diff_subscriber(diff_capture.clone()));
        Ok(Self {
            inner,
            last_persisted_vv: VersionVector::default(),
            events: Mutex::new(VecDeque::new()),
            undo,
            item_index,
            file_index: Mutex::new(FileIndex::default()),
            diff_capture,
            notes_shadows: Mutex::new(HashMap::new()),
            search: Mutex::new(SearchIndex::new()),
            _diff_sub,
            author: None,
            personal: false,
        })
    }

    /// Empty doc — used by device 2 before snapshot import.
    pub fn empty() -> Self {
        Self::empty_inner(LoroDoc::new())
    }

    /// As [`empty`](Self::empty), but with an explicit Loro peer id —
    /// same contract as [`new_with_peer`](Self::new_with_peer). Used by
    /// `boot_doc` so replayed history and subsequent local commits share
    /// the doc's stored peer.
    pub fn empty_with_peer(peer: u64) -> Result<Self, DocError> {
        let inner = LoroDoc::new();
        inner.set_peer_id(peer)?;
        Ok(Self::empty_inner(inner))
    }

    fn empty_inner(inner: LoroDoc) -> Self {
        let undo = Mutex::new(make_undo_manager(&inner));
        let item_index = Mutex::new(ProjectionIndex::default());
        let diff_capture = Arc::new(Mutex::new(DiffCapture::default()));
        let _diff_sub = inner.subscribe_root(make_diff_subscriber(diff_capture.clone()));
        Self {
            last_persisted_vv: inner.oplog_vv(),
            inner,
            events: Mutex::new(VecDeque::new()),
            undo,
            item_index,
            file_index: Mutex::new(FileIndex::default()),
            diff_capture,
            notes_shadows: Mutex::new(HashMap::new()),
            search: Mutex::new(SearchIndex::new()),
            _diff_sub,
            author: None,
            personal: false,
        }
    }

    /// Set (or clear) the account id stamped into `created_by` on items
    /// this handle creates from now on. Hosts call it once at boot, after
    /// replay and before the replica takes the doc: the web client with
    /// the session's account id, the CLI with the profile's. Existing
    /// items are untouched; a trimmed-empty id clears. Attribution is
    /// per write, not per doc, so the same doc opened by two members
    /// stamps each one's own id.
    /// Say whether this is the account's personal workspace (Home).
    /// Hosts call it at boot beside [`Doc::set_author`]: which doc is
    /// Home is the account's membership, which the doc's content does
    /// not hold. Home is one person, so assignment does not exist
    /// there (`spec/sharing-plan.md` "Assignment"): an import lands
    /// unassigned and the Assigned read skips the doc.
    pub fn set_personal(&mut self, personal: bool) {
        self.personal = personal;
    }

    pub fn is_personal(&self) -> bool {
        self.personal
    }

    pub fn set_author(&mut self, account_id: Option<&str>) {
        self.author = account_id
            .map(str::trim)
            .filter(|a| !a.is_empty())
            .map(str::to_string);
    }

    /// The account id local item creation is attributed to, if any.
    pub fn author(&self) -> Option<&str> {
        self.author.as_deref()
    }

    /// Oplog counter end of the local peer — how many ops this peer id
    /// has ever committed, imported history included.
    fn local_peer_counter(&self) -> i32 {
        self.inner
            .oplog_vv()
            .get(&self.inner.peer_id())
            .copied()
            .unwrap_or(0)
    }

    /// Re-bind the per-session UndoManager at the current oplog frontier.
    ///
    /// Loro's UndoManager advances its internal "next counter" only on
    /// Local-triggered events; an *import* that carries ops for the
    /// local peer (boot replay under the doc's stable peer id — see
    /// `spec/peer-id-plan.md`) leaves it stale, so the next local commit
    /// would record one undo span stretching back through the imported
    /// history. Recreating the manager clears both stacks, which is
    /// sound: same-peer ops arriving by import were never produced by
    /// this session and must not be undoable here.
    ///
    /// Also called after a hard delete (`hard_delete_items`): emptying
    /// the bin is advertised as permanent, so neither the delete nor
    /// anything before it may be undone afterwards.
    fn rearm_undo(&self) {
        let mut um = self.undo.lock().expect("undo mutex poisoned");
        *um = make_undo_manager(&self.inner);
    }

    fn begin_diff_capture(&self, mode: DiffCaptureMode) {
        let mut capture = self.diff_capture.lock().expect("diff capture poisoned");
        capture.diffs.clear();
        capture.mode = mode;
    }

    fn finish_diff_capture(&self) -> Vec<CapturedDiff> {
        let mut capture = self.diff_capture.lock().expect("diff capture poisoned");
        capture.mode = DiffCaptureMode::None;
        std::mem::take(&mut capture.diffs)
    }

    /// Recompute the whole [`ProjectionIndex`] from the doc. O(items +
    /// order entries); used on boot, after bulk operations, and by the
    /// translation fallback.
    fn rebuild_index(&self) {
        *self.item_index.lock().expect("item index mutex poisoned") = self.compute_index();
        self.rebuild_file_index();
        // Whatever reached here changed more than any event names; the
        // search index rebuilds whole on its next query.
        self.search
            .lock()
            .expect("search index mutex poisoned")
            .mark_all_dirty();
    }

    /// Build a fresh [`ProjectionIndex`] straight from the Loro
    /// containers, without installing it. Shared by `rebuild_index` and
    /// the test-side "does the incremental index match the doc" check.
    fn compute_index(&self) -> ProjectionIndex {
        let items = self.items();
        let mut idx = ProjectionIndex {
            live_lists: self.all_lists().into_iter().map(|l| l.id).collect(),
            ..ProjectionIndex::default()
        };
        let keys: Vec<String> = items.keys().map(|k| k.to_string()).collect();
        for id in keys {
            let Some(map) = item_map_of(&items, &id) else {
                continue;
            };
            let meta = idx.resolve(item_meta(&map));
            idx.set_meta(&id, meta);
        }
        let mut candidates: HashSet<String> = idx.members.keys().cloned().collect();
        candidates.extend(idx.live_lists.iter().cloned());
        // `order/inbox` is dead (`spec/inbox-plan.md`): never loaded.
        candidates.remove(LIST_INBOX);
        for list_id in &candidates {
            let order = self.order_list(list_id);
            let mut raw = Vec::with_capacity(order.len());
            for i in 0..order.len() {
                raw.push(scalar_entry_at(&order, i));
            }
            idx.raw_orders.insert(list_id.clone(), raw);
        }
        for list_id in &candidates {
            idx.refresh_open(list_id);
        }
        idx.refresh_open(LIST_INBOX);
        idx
    }

    pub fn last_persisted_vv(&self) -> &VersionVector {
        &self.last_persisted_vv
    }

    /// Snapshot of the oplog VV — every commit currently in the log,
    /// across every peer we've seen. The replica captures this at the
    /// moment of an export and feeds it back via `mark_persisted_at`
    /// once the exported bytes are durably in the WAL, so a mutation
    /// committed *during* the append isn't silently skipped.
    pub fn oplog_vv(&self) -> VersionVector {
        self.inner.oplog_vv()
    }

    /// The Loro peer id local commits are minted under.
    pub fn peer_id(&self) -> u64 {
        self.inner.peer_id()
    }

    /// True iff there are commits not yet captured into the local WAL.
    pub fn has_uncaptured_ops(&self) -> bool {
        // Only this device's own ops can be uncaptured: every other
        // peer's reached the oplog through an import.
        let own = self.inner.peer_id();
        let held = self.inner.oplog_vv().get(&own).copied().unwrap_or(0);
        held > self.last_persisted_vv.get(&own).copied().unwrap_or(0)
    }

    // ---------- mutations: items ----------

    /// Seed a brand-new doc's Inbox with `WELCOME_ITEM`. One ordinary
    /// committed op, so the creating client must bind the doc's stored
    /// peer id first and only the *creating* client calls it (genesis stays
    /// an empty baseline, see `seed_builtins`); other devices receive
    /// it through sync. Returns the new item's id.
    pub fn seed_welcome(&self) -> Result<String, DocError> {
        self.add_item(LIST_INBOX, WELCOME_ITEM)
    }

    pub fn add_item(&self, list_id: &str, text: &str) -> Result<String, DocError> {
        self.add_item_at(list_id, text, usize::MAX)
    }

    /// Insert a new item as the `target_index`-th open entry of
    /// `list_id`, in a single Loro commit. `target_index` past the end
    /// of the visible open items appends.
    pub fn add_item_at(
        &self,
        list_id: &str,
        text: &str,
        target_index: usize,
    ) -> Result<String, DocError> {
        let ids = self.add_items_at(list_id, &[text], target_index)?;
        Ok(ids.into_iter().next().expect("one text yields one id"))
    }

    /// Bulk-insert `texts` as a contiguous run of open items starting
    /// at the `target_index`-th visible position of `list_id`. All
    /// inserts land in a single Loro commit (one outbound op group).
    /// Validation is upfront: any empty-after-trim entry rejects the
    /// whole batch so callers don't see partial state.
    pub fn add_items_at(
        &self,
        list_id: &str,
        texts: &[&str],
        target_index: usize,
    ) -> Result<Vec<String>, DocError> {
        self.add_items_at_impl(list_id, texts, target_index, WorkflowState::Backlog)
    }

    /// Board open-lane quick-capture: append a new item directly in the
    /// open workflow state `state`, one commit (`spec/board.md`
    /// "Capture"). Rejects the closed states — the Done lane logs
    /// completions via create-then-transition, not direct capture.
    pub fn add_item_in_state(
        &self,
        list_id: &str,
        text: &str,
        state: WorkflowState,
    ) -> Result<String, DocError> {
        self.add_item_in_state_at(list_id, text, state, usize::MAX)
    }

    /// Board open-lane quick-capture at a position: insert a new item in
    /// state `state` as the `target_index`-th open entry of `list_id`,
    /// one commit. `target_index` addresses the list's Open projection —
    /// the same index space as `add_item_at`.
    pub fn add_item_in_state_at(
        &self,
        list_id: &str,
        text: &str,
        state: WorkflowState,
        target_index: usize,
    ) -> Result<String, DocError> {
        if !state.is_open() {
            return Err(DocError::Invalid(
                "can only capture directly into an open workflow state".into(),
            ));
        }
        let ids = self.add_items_at_impl(list_id, &[text], target_index, state)?;
        Ok(ids.into_iter().next().expect("one text yields one id"))
    }

    /// Duplicate an item: a new item in the same list with the same
    /// text, notes, `when`, duration and place. Returns the
    /// copy's id. The copy of an open item keeps its workflow state and
    /// sits directly after the original; the copy of a closed one is a
    /// fresh Backlog item at the end of the list. Not copied: the id,
    /// the creation and reflection stamps (the copy is created now, by
    /// this author), a pending `when` suggestion, and any Starred
    /// reference. A binned item is refused.
    ///
    /// Composed from the typed setters, so it is one commit per field
    /// the original has set, not one in all: a failure part-way leaves
    /// a partial copy, and workspace undo takes it back a field at a
    /// time.
    pub fn duplicate_item(&self, item_id: &str) -> Result<String, DocError> {
        let item = self
            .get_item(item_id)
            .ok_or_else(|| DocError::ItemNotFound(item_id.to_string()))?;
        if item.is_binned() {
            return Err(DocError::Invalid("can't duplicate a binned item".into()));
        }
        let (state, index) = if item.state.is_open() {
            let after = self
                .open_item_ids(&item.list_id)
                .iter()
                .position(|id| id == item_id)
                .map_or(usize::MAX, |i| i + 1);
            (item.state, after)
        } else {
            (WorkflowState::Backlog, usize::MAX)
        };
        let copy = self.add_item_in_state_at(&item.list_id, &item.text, state, index)?;
        if let Some(when) = item.when_stored() {
            // Before the duration: a timed `when` defaults one, which
            // the original's then replaces.
            self.write_item_when(&copy, Some(when.to_string()))?;
        }
        if item.event {
            self.set_item_event(&copy, true)?;
        }
        if item.duration.is_some() {
            self.set_item_duration(&copy, item.duration)?;
        }
        if let Some(assignee) = &item.assignee {
            self.set_item_assignee(&copy, Some(assignee))?;
        }
        if let Some(place) = &item.place {
            self.set_item_place(&copy, Some(place))?;
        }
        for sub in &item.subtasks {
            self.add_subtask(&copy, &sub.text, None, sub.done)?;
        }
        if !item.notes.is_empty() {
            self.apply_notes_delta(
                &copy,
                &[NotesDeltaOp::Insert {
                    insert: item.notes.clone(),
                }],
            )?;
        }
        Ok(copy)
    }

    fn add_items_at_impl(
        &self,
        list_id: &str,
        texts: &[&str],
        target_index: usize,
        state: WorkflowState,
    ) -> Result<Vec<String>, DocError> {
        // An empty text is an untitled item (`spec/data-model.md`).
        let trimmed: Vec<&str> = texts.iter().map(|t| t.trim()).collect();
        self.assert_list_exists(list_id)?;
        if trimmed.is_empty() {
            return Ok(Vec::new());
        }
        // Inbox is a queue (`spec/inbox-plan.md`): a capture writes no
        // order entry and the requested index is ignored.
        let queued = list_id == LIST_INBOX;
        let plan = self.plan_target(list_id, target_index, true, None);
        let raw_pos = plan.raw_pos;
        let items = self.items();
        let order = self.order_list(list_id);
        let mut ids = Vec::with_capacity(trimmed.len());
        let mut pending: Vec<(String, String, String, i64)> = Vec::with_capacity(trimmed.len());
        for (i, text) in trimmed.iter().enumerate() {
            let id = new_id();
            let placement = new_placement(list_id);
            let now = now_millis();
            let map = items.insert_container(&id, LoroMap::new())?;
            map.insert(KEY_ID, id.as_str())?;
            map.insert(KEY_TEXT, *text)?;
            map.insert(KEY_CREATED_AT, now)?;
            if let Some(author) = &self.author {
                map.insert(KEY_CREATED_BY, author.as_str())?;
            }
            write_location(&map, list_id, &placement)?;
            if state != WorkflowState::Backlog {
                // Direct capture into a non-default open lane: write the
                // register (and the started_at stamp when the lane is
                // In Progress) in the same commit (`spec/board.md`).
                write_workflow(&map, state, now, None)?;
                if state == WorkflowState::InProgress {
                    map.insert(KEY_STARTED_AT, now)?;
                }
            }
            if !queued {
                let entry = OrderEntry {
                    item_id: id.clone(),
                    placement_id: placement.clone(),
                }
                .encode();
                let at = raw_pos + i;
                if at >= order.len() {
                    order.push(entry.as_str())?;
                } else {
                    order.insert(at, entry.as_str())?;
                }
            }
            pending.push((id.clone(), placement, (*text).to_string(), now));
            ids.push(id);
        }
        self.inner.commit();
        let open = {
            let mut guard = self.item_index.lock().expect("item index mutex poisoned");
            for (i, (id, placement, _, now)) in pending.iter().enumerate() {
                guard.set_meta(
                    id,
                    ItemMeta {
                        list_id: list_id.to_string(),
                        located_in: list_id.to_string(),
                        placement_id: placement.clone(),
                        open: true,
                        event: false,
                        dated: false,
                        created_at: *now,
                        inbox_at: None,
                    },
                );
                if queued {
                    continue;
                }
                let raw = guard.raw_orders.entry(list_id.to_string()).or_default();
                let at = (raw_pos + i).min(raw.len());
                raw.insert(
                    at,
                    Some(OrderEntry {
                        item_id: id.clone(),
                        placement_id: placement.clone(),
                    }),
                );
                guard.bump_visible(list_id, 1);
            }
            match plan.open_pos {
                Some(pos) if !queued => {
                    for (i, (id, ..)) in pending.iter().enumerate() {
                        guard.splice_open_in(list_id, id, pos.saturating_add(i));
                    }
                    guard.open_by_list.get(list_id).cloned().unwrap_or_default()
                }
                _ => guard.refresh_open(list_id),
            }
        };
        for (id, _, text, now) in pending {
            let open_index = open.iter().position(|x| x == &id);
            self.push_event(AppEvent::ItemAdded {
                id,
                list_id: list_id.to_string(),
                text,
                notes: String::new(),
                created_at: now,
                created_by: self.author.clone(),
                assignee: None,
                subtasks: Vec::new(),
                files: Vec::new(),
                state,
                lifecycle_at: now,
                started_at: (state == WorkflowState::InProgress).then_some(now),
                done_at: None,
                binned_at: None,
                when_zone: None,
                when: None,
                when_suggested: None,
                event: false,
                duration: None,
                place: None,
                open_index,
            });
        }
        Ok(ids)
    }

    pub fn edit_item_text(&self, item_id: &str, text: &str) -> Result<(), DocError> {
        // Empty un-titles the item (`spec/data-model.md`).
        let text = text.trim();
        let map = self.find_item(item_id)?;
        map.insert(KEY_TEXT, text)?;
        self.inner.commit();
        self.push_event(AppEvent::ItemTextChanged {
            id: item_id.to_string(),
            text: text.to_string(),
        });
        Ok(())
    }

    /// Start streaming an item's notes as deltas. Returns the current
    /// plain text, which the caller's editor loads; from here on every
    /// remote (or other-tab, or undo) change to this item's notes is
    /// emitted as an `ItemNotesDelta` in UTF-16 units alongside the
    /// whole-string `ItemNotesChanged`. Call `unsubscribe_notes` when the
    /// editor closes. Subscribing again re-syncs (returns the text and
    /// resets the shadow), which is the recovery step after `FullResync`.
    pub fn subscribe_notes(&self, item_id: &str) -> Result<String, DocError> {
        let map = self.find_item(item_id)?;
        let notes = read_text(&map, KEY_NOTES).unwrap_or_default();
        self.notes_shadows
            .lock()
            .expect("notes shadows mutex poisoned")
            .insert(item_id.to_string(), notes.clone());
        Ok(notes)
    }

    /// Stop streaming an item's notes. Unknown ids are ignored.
    pub fn unsubscribe_notes(&self, item_id: &str) {
        self.notes_shadows
            .lock()
            .expect("notes shadows mutex poisoned")
            .remove(item_id);
    }

    /// Apply an editor delta (UTF-16 units) to an item's notes. One
    /// commit, origin `notes:<item id>`, excluded from workspace undo.
    /// This is the only notes write: clients express whole-value sets
    /// as the diff against the current text (the web store's
    /// `setItemNotes`, the CLI's welcome seed), so no notes commit ever
    /// carries the default origin. A delta that changes nothing writes
    /// nothing and emits nothing.
    /// The whole delta is validated against the current text before
    /// anything is written: an out-of-range retain / delete, or a
    /// position that would split a surrogate pair, rejects with
    /// `Invalid` and leaves the doc untouched. Emits `ItemNotesChanged`
    /// with the resulting plain text; no `ItemNotesDelta` (the caller
    /// already has the delta).
    pub fn apply_notes_delta(&self, item_id: &str, delta: &[NotesDeltaOp]) -> Result<(), DocError> {
        let map = self.find_item(item_id)?;
        let text = map.ensure_mergeable_text(KEY_NOTES)?;
        let current = text.to_string();
        validate_utf16_delta(&current, delta)?;
        let mut pos = 0usize;
        for op in delta {
            match op {
                NotesDeltaOp::Retain { retain } => pos += retain,
                NotesDeltaOp::Delete { delete } => text.delete_utf16(pos, *delete)?,
                NotesDeltaOp::Insert { insert } => {
                    text.insert_utf16(pos, insert)?;
                    pos += insert.encode_utf16().count();
                }
            }
        }
        self.inner
            .commit_with(CommitOptions::new().origin(&format!("{NOTES_ORIGIN_PREFIX}{item_id}")));
        let notes = text.to_string();
        if notes == current {
            // Nothing changed (empty delta, or inserts / deletes of zero
            // length): no op was written, so no phantom event either.
            return Ok(());
        }
        self.refresh_notes_shadow(item_id, &notes);
        self.push_event(AppEvent::ItemNotesChanged {
            id: item_id.to_string(),
            notes,
        });
        Ok(())
    }

    /// View-diff paths (`emit_item_diffs` / `emit_state_diff`) know only
    /// the whole strings; give subscribed editors a replace delta for
    /// each `ItemNotesChanged` they produced.
    fn emit_notes_deltas_for(&self, emitted: &[AppEvent]) {
        for ev in emitted {
            if let AppEvent::ItemNotesChanged { id, notes } = ev {
                self.emit_notes_delta(id, &[], notes);
            }
        }
    }

    /// Point a subscribed item's shadow at `notes`; no-op when the item
    /// is not subscribed.
    fn refresh_notes_shadow(&self, item_id: &str, notes: &str) {
        let mut shadows = self
            .notes_shadows
            .lock()
            .expect("notes shadows mutex poisoned");
        if let Some(shadow) = shadows.get_mut(item_id) {
            *shadow = notes.to_string();
        }
    }

    /// Emit `ItemNotesDelta` for a subscribed item after a translated
    /// change. `deltas` are the captured Loro text diffs for this frame
    /// in order (scalar units); an empty slice means the change was
    /// wholesale (a container re-set), so the delta is a full replace.
    /// If a delta does not fit the shadow, the shadow was out of step
    /// and a full replace is emitted instead; either way the shadow
    /// ends equal to `post`.
    fn emit_notes_delta(&self, item_id: &str, deltas: &[Vec<TextDelta>], post: &str) {
        let mut shadows = self
            .notes_shadows
            .lock()
            .expect("notes shadows mutex poisoned");
        let Some(shadow) = shadows.get_mut(item_id) else {
            return;
        };
        let mut out: Vec<NotesDeltaOp> = Vec::new();
        let mut cur = shadow.clone();
        let mut ok = !deltas.is_empty();
        if ok {
            for d in deltas {
                match utf16_delta_from_scalar(&cur, d) {
                    Some((ops, next)) => {
                        out = compose_utf16_deltas(&out, &ops);
                        cur = next;
                    }
                    None => {
                        ok = false;
                        break;
                    }
                }
            }
            if ok && cur != post {
                ok = false;
            }
        }
        if !ok {
            out = replace_delta(shadow, post);
        }
        *shadow = post.to_string();
        drop(shadows);
        if !out.is_empty() {
            self.push_event(AppEvent::ItemNotesDelta {
                id: item_id.to_string(),
                delta: out,
            });
        }
    }

    /// Assign an item to one member, or unassign it. `Some(account_id)`
    /// writes the trimmed id to the `assignee` register; `None` deletes
    /// the key. One Loro commit. An empty or over-long id is rejected
    /// with `Invalid`. The id is not checked against the member list
    /// (the core has none): hosts offer members and render an id they
    /// cannot resolve as a former member. Writing the value already
    /// held is a no-op: no commit, no event.
    pub fn set_item_assignee(&self, item_id: &str, assignee: Option<&str>) -> Result<(), DocError> {
        let normalized = match assignee.map(str::trim) {
            Some("") => return Err(DocError::Invalid("assignee is empty".into())),
            Some(a) if a.len() > MAX_ASSIGNEE_LEN => {
                return Err(DocError::Invalid("assignee is too long".into()));
            }
            other => other.map(str::to_string),
        };
        let map = self.find_item(item_id)?;
        if read_string(&map, KEY_ASSIGNEE).filter(|s| !s.is_empty()) == normalized {
            return Ok(());
        }
        match &normalized {
            Some(a) => map.insert(KEY_ASSIGNEE, a.as_str())?,
            None => {
                let _ = map.delete(KEY_ASSIGNEE);
            }
        }
        self.inner.commit();
        self.push_event(AppEvent::ItemAssigneeChanged {
            id: item_id.to_string(),
            assignee: normalized,
        });
        Ok(())
    }

    /// Set or clear an item's planned date. `Some(value)` validates a
    /// `YYYY-MM-DD` (all-day), `YYYY-MM-DDTHH:MM` (timed) or
    /// `YYYY-MM-DDTHH:MM[Zone]` (timed, fixed to a zone) value and
    /// writes the `when` register; `None` deletes the key. One Loro
    /// commit. Malformed values — seconds, offsets, a zone this device's
    /// tzdb does not know — are rejected with `Invalid` and never touch
    /// the doc.
    ///
    /// A value without a zone is wall time on this device, the shape
    /// [`ItemView::when`] has. Written to an item whose `when` is fixed
    /// to a zone, a timed one keeps the zone: it is re-expressed there,
    /// so a client that only knows local wall time moves the instant
    /// without unpinning the item. An all-day value drops the zone (a
    /// day has none); [`set_item_when_zone`](Self::set_item_when_zone)
    /// with `None` makes a timed value floating.
    ///
    /// The `duration` register moves with it in the same commit at both
    /// ends: a timed value landing on an
    /// item with no duration writes `DEFAULT_DURATION_MINUTES` (a start
    /// implies an end; an existing length is left alone), and clearing
    /// the `when` clears any duration (a length without a start is
    /// meaningless, and leaving it would resurface on the next date
    /// set). Going timed → all-day keeps it, so re-adding a time
    /// restores the end. Either duration write is reported by its own
    /// `ItemDurationChanged` after the `ItemWhenChanged`.
    pub fn set_item_when(&self, item_id: &str, when: Option<&str>) -> Result<(), DocError> {
        let normalized = match when {
            Some(raw) => Some(parse_when(raw)?),
            None => None,
        };
        let stored = match normalized {
            Some(value) => Some(match zone::split(&value) {
                (_, Some(z)) if !zone::is_known(z) => {
                    return Err(DocError::Invalid(format!("unknown time zone: {z:?}")));
                }
                (_, Some(_)) => value,
                (wall, None) if when_is_timed(wall) => {
                    let map = self.find_item(item_id)?;
                    let current = read_string(&map, KEY_WHEN).unwrap_or_default();
                    match zone::split(&current).1 {
                        // A zone this device cannot convert into keeps
                        // the digits, as the view showed them.
                        Some(z) => {
                            zone::join(zone::wall_in_zone(wall, z).as_deref().unwrap_or(wall), z)
                        }
                        None => value,
                    }
                }
                _ => value,
            }),
            None => None,
        };
        self.write_item_when(item_id, stored)
    }

    /// Pin an item's timed `when` to an IANA zone, or make it floating
    /// again (`None`). Pinning keeps the wall-clock digits the register
    /// holds and changes what they mean: 14:00 floating, or 14:00 in
    /// Paris, becomes 14:00 in `zone`, as a calendar's zone picker
    /// does. Unpinning keeps what this device shows: the value becomes
    /// the floating wall time [`ItemView::when`] had. `Invalid` when the
    /// item has no timed `when` or the tzdb does not know the zone. One
    /// Loro commit; none when nothing would change.
    pub fn set_item_when_zone(&self, item_id: &str, zone: Option<&str>) -> Result<(), DocError> {
        let map = self.find_item(item_id)?;
        let current = read_string(&map, KEY_WHEN).unwrap_or_default();
        let (wall, old) = zone::split(&current);
        if !when_is_timed(wall) {
            return Err(DocError::Invalid(
                "a time zone needs a when with a time".to_string(),
            ));
        }
        let next = match zone.map(str::trim) {
            Some(z) if !zone::is_known(z) => {
                return Err(DocError::Invalid(format!("unknown time zone: {z:?}")));
            }
            Some(z) => zone::join(wall, z),
            None if old.is_none() => return Ok(()),
            None => zone::localize(&current),
        };
        if next == current {
            return Ok(());
        }
        self.write_item_when(item_id, Some(next))
    }

    /// Write an already-validated `when` register value (or delete the
    /// key) with everything that moves with it; the body of
    /// [`set_item_when`](Self::set_item_when).
    fn write_item_when(&self, item_id: &str, normalized: Option<String>) -> Result<(), DocError> {
        let map = self.find_item(item_id)?;
        let (was_event, was_dated) = (is_event(&map), is_dated(&map));
        // `Some(Some(n))`: duration written; `Some(None)`: cleared.
        let mut duration_change: Option<Option<u32>> = None;
        let mut suggestion_cleared = false;
        match &normalized {
            Some(value) => {
                map.insert(KEY_WHEN, value.as_str())?;
                if when_is_timed(value) && read_duration(&map).is_none() {
                    map.insert(KEY_DURATION, i64::from(DEFAULT_DURATION_MINUTES))?;
                    duration_change = Some(Some(DEFAULT_DURATION_MINUTES));
                }
                // A date, however it was set, answers a pending suggestion.
                if read_string(&map, KEY_WHEN_SUGGESTED).is_some() {
                    let _ = map.delete(KEY_WHEN_SUGGESTED);
                    suggestion_cleared = true;
                }
            }
            None => {
                let _ = map.delete(KEY_WHEN);
                if read_duration(&map).is_some() {
                    let _ = map.delete(KEY_DURATION);
                    duration_change = Some(None);
                }
                // The event flag goes with the date, so it cannot come
                // back on the next date set (`spec/events-plan.md`).
                if map.get(KEY_EVENT).is_some() {
                    let _ = map.delete(KEY_EVENT);
                }
            }
        }
        self.inner.commit();
        // A date coming or going moves an Inbox item out of or back
        // into Inbox's Open projection (`spec/inbox-plan.md`).
        let open_index = if was_dated != is_dated(&map) {
            self.sync_item_openness(item_id, &map)
        } else {
            // A change of shape can flip the event (24 hours timed is
            // an event, one whole day is not): keep the index's copy.
            if was_event != is_event(&map) {
                self.sync_item_openness(item_id, &map);
            }
            None
        };
        self.push_event(AppEvent::ItemWhenChanged {
            id: item_id.to_string(),
            when: normalized.as_deref().map(zone::localize),
            when_zone: normalized
                .as_deref()
                .and_then(|w| zone::split(w).1)
                .map(str::to_string),
            open_index,
        });
        // A `when` coming or going beside a set flag flips the effective
        // event (the flag can outlive its date under concurrent edits),
        // and so can a change of shape beside a day-long duration.
        if was_event != is_event(&map) {
            self.push_event(AppEvent::ItemEventChanged {
                id: item_id.to_string(),
                event: is_event(&map),
            });
        }
        if let Some(duration) = duration_change {
            self.push_event(AppEvent::ItemDurationChanged {
                id: item_id.to_string(),
                duration,
            });
        }
        if suggestion_cleared {
            self.push_event(AppEvent::ItemWhenSuggestedChanged {
                id: item_id.to_string(),
                when_suggested: None,
            });
        }
        Ok(())
    }

    /// Mark an item as an event, or as a task again
    /// (`spec/events-plan.md`). An event happens rather than being done:
    /// its past `when` has gone by instead of being overdue. `true`
    /// needs a `when` (`Invalid` without one: the flag is a property of
    /// the date); `false` deletes the key. One Loro commit; a write that
    /// would change nothing makes none. Nothing else about the item
    /// changes, where it shows included. An item that spans days is an
    /// event whatever the flag says (`spans_days`), so `false` there
    /// clears the flag and changes nothing a view shows until the span
    /// is back to one day.
    pub fn set_item_event(&self, item_id: &str, event: bool) -> Result<(), DocError> {
        let map = self.find_item(item_id)?;
        if event_flag(&map) == event {
            return Ok(());
        }
        let was_event = is_event(&map);
        if event {
            if !is_dated(&map) {
                return Err(DocError::Invalid("an event needs a date".into()));
            }
            map.insert(KEY_EVENT, true)?;
        } else {
            let _ = map.delete(KEY_EVENT);
        }
        self.inner.commit();
        if was_event != is_event(&map) {
            // Keeps the index's copy of the flag in step; no projection
            // depends on it.
            self.sync_item_openness(item_id, &map);
            self.push_event(AppEvent::ItemEventChanged {
                id: item_id.to_string(),
                event,
            });
        }
        Ok(())
    }

    /// Set or clear an item's pending date suggestion: a `when`-shaped
    /// value (validated as `set_item_when` validates) a client read out
    /// of the title, held until the user answers. `None` deletes the
    /// key, which is how a "no" is recorded: nothing is kept of a
    /// declined suggestion, and a client only writes a new one when a
    /// title edit brings a new phrase. One Loro commit; a write that
    /// would change nothing makes none. Independent of `when` at the
    /// register level: a suggestion beside a set `when` (a concurrent
    /// write) is ignored by views.
    pub fn set_item_when_suggested(
        &self,
        item_id: &str,
        when: Option<&str>,
    ) -> Result<(), DocError> {
        let normalized = match when {
            Some(raw) => Some(parse_floating_when(raw)?),
            None => None,
        };
        let map = self.find_item(item_id)?;
        let current = read_string(&map, KEY_WHEN_SUGGESTED).filter(|s| !s.is_empty());
        if current == normalized {
            return Ok(());
        }
        match &normalized {
            Some(value) => map.insert(KEY_WHEN_SUGGESTED, value.as_str())?,
            None => {
                let _ = map.delete(KEY_WHEN_SUGGESTED);
            }
        }
        self.inner.commit();
        self.push_event(AppEvent::ItemWhenSuggestedChanged {
            id: item_id.to_string(),
            when_suggested: normalized,
        });
        Ok(())
    }

    /// Accept an item's pending date suggestion: its value becomes the
    /// `when` (with the default duration `set_item_when` writes beside a
    /// timed value) and the suggestion is cleared, in one Loro commit, so
    /// one undo step puts the question back. Returns whether there was a
    /// suggestion to accept; `false` touches nothing.
    pub fn accept_item_when_suggestion(&self, item_id: &str) -> Result<bool, DocError> {
        let map = self.find_item(item_id)?;
        let Some(value) =
            read_string(&map, KEY_WHEN_SUGGESTED).and_then(|s| parse_floating_when(&s).ok())
        else {
            return Ok(false);
        };
        self.set_item_when(item_id, Some(&value))?;
        Ok(true)
    }

    /// Set or clear an item's duration in whole minutes. `Some(n)` must
    /// be in `1..=MAX_DURATION_MINUTES` or the call rejects with
    /// `Invalid`; `None` deletes the key. One Loro commit. Independent of
    /// `when` at the register level (no cross-field check, so concurrent
    /// edits can never leave the doc invalid); a duration beside an
    /// absent `when` is simply ignored by views. A length that takes
    /// the span past one day makes the item an event, and one that
    /// brings it back makes it what its flag says (`spans_days`):
    /// reported by an `ItemEventChanged` after the `ItemDurationChanged`.
    pub fn set_item_duration(&self, item_id: &str, duration: Option<u32>) -> Result<(), DocError> {
        if let Some(n) = duration
            && (n == 0 || n > MAX_DURATION_MINUTES)
        {
            return Err(DocError::Invalid(format!(
                "duration must be 1..={MAX_DURATION_MINUTES} minutes: {n}"
            )));
        }
        let map = self.find_item(item_id)?;
        let was_event = is_event(&map);
        match duration {
            Some(n) => map.insert(KEY_DURATION, i64::from(n))?,
            None => {
                let _ = map.delete(KEY_DURATION);
            }
        }
        self.inner.commit();
        self.push_event(AppEvent::ItemDurationChanged {
            id: item_id.to_string(),
            duration,
        });
        let event = is_event(&map);
        if was_event != event {
            self.sync_item_openness(item_id, &map);
            self.push_event(AppEvent::ItemEventChanged {
                id: item_id.to_string(),
                event,
            });
        }
        Ok(())
    }

    /// Set (`Some`) or clear (`None`) an item's place. The value is
    /// canonicalised by `Place::normalized` (trimmed, bounded, coordinates
    /// as a pair); a bad value returns `Invalid` and leaves the doc
    /// untouched. Written as one atomic plain map value, so a label and
    /// its coordinates always arrive together. One Loro commit.
    pub fn set_item_place(&self, item_id: &str, place: Option<&Place>) -> Result<(), DocError> {
        let place = place.map(Place::normalized).transpose()?;
        let map = self.find_item(item_id)?;
        match &place {
            Some(p) => map.insert(KEY_PLACE, p.to_loro_value())?,
            None => {
                let _ = map.delete(KEY_PLACE);
            }
        }
        self.inner.commit();
        self.push_event(AppEvent::ItemPlaceChanged {
            id: item_id.to_string(),
            place,
        });
        Ok(())
    }

    // ---------- place alerts (`spec/place-alerts.md`) ----------

    fn place_alerts_map(&self) -> LoroMap {
        self.inner.get_map(PLACE_ALERTS_CONTAINER)
    }

    /// Ask for (`true`) or stop (`false`) an alert on arriving at an
    /// item's place. Called on Home, for an item of any doc: the item
    /// is not looked up, so the caller checks it. One Loro commit; a
    /// write that would change nothing makes none.
    pub fn set_place_alert(&self, item_id: &str, on: bool) -> Result<(), DocError> {
        if self.has_place_alert(item_id) == on {
            return Ok(());
        }
        let map = self.place_alerts_map();
        if on {
            map.insert(item_id, true)?;
        } else {
            map.delete(item_id)?;
        }
        self.inner.commit();
        self.push_event(AppEvent::PlaceAlertsChanged);
        Ok(())
    }

    /// Whether an alert was asked for on `item_id`.
    pub fn has_place_alert(&self, item_id: &str) -> bool {
        matches!(
            self.place_alerts_map().get(item_id),
            Some(ValueOrContainer::Value(LoroValue::Bool(true)))
        )
    }

    /// The ids of every item an alert was asked for, in no order. An
    /// id whose item is gone, closed or without a place stays until
    /// turned off: the reader keeps the ones that can alert.
    pub fn place_alert_ids(&self) -> Vec<String> {
        let mut ids = Vec::new();
        self.place_alerts_map().for_each(|key, value| {
            if matches!(value, ValueOrContainer::Value(LoroValue::Bool(true))) {
                ids.push(key.to_string());
            }
        });
        ids
    }

    // ---------- subtasks (`spec/subtasks.md`) ----------

    fn subtasks_changed(&self, item_id: &str, map: &LoroMap) {
        self.inner.commit();
        self.push_event(AppEvent::ItemSubtasksChanged {
            id: item_id.to_string(),
            subtasks: read_subtasks(map),
        });
    }

    /// The item's subtask list and the node `subtask_id` names, with
    /// its raw index.
    fn find_subtask(
        &self,
        map: &LoroMap,
        subtask_id: &str,
    ) -> Result<(LoroMovableList, SubtaskNodes, usize), DocError> {
        let missing = || DocError::Invalid(format!("no such subtask: {subtask_id}"));
        let (list, nodes) = subtask_nodes(map).ok_or_else(missing)?;
        let at = nodes
            .iter()
            .position(|(_, s)| s.id == subtask_id)
            .ok_or_else(missing)?;
        Ok((list, nodes, at))
    }

    /// Add a subtask to an item at `index` of its subtasks (`None`, or
    /// past the end, appends), ticked if `done`. Returns the new
    /// subtask's id. The text is trimmed; empty or overlong is
    /// `Invalid`, as is a full list. One Loro commit.
    pub fn add_subtask(
        &self,
        item_id: &str,
        text: &str,
        index: Option<usize>,
        done: bool,
    ) -> Result<String, DocError> {
        let text = normalize_subtask_text(text)?;
        let map = self.find_item(item_id)?;
        let list = map.ensure_mergeable_movable_list(KEY_SUBTASKS)?;
        let nodes = subtask_nodes(&map).map(|(_, n)| n).unwrap_or_default();
        if nodes.len() >= MAX_SUBTASKS {
            return Err(DocError::Invalid("too many subtasks".into()));
        }
        let raw = index
            .and_then(|i| nodes.get(i))
            .map_or(list.len(), |(raw, _)| *raw);
        let node = Subtask {
            id: new_id(),
            text,
            done,
        };
        list.insert(raw, node.to_loro_value())?;
        self.subtasks_changed(item_id, &map);
        Ok(node.id)
    }

    /// Rewrite a subtask's text (trimmed; empty or overlong is
    /// `Invalid`). Writing the text it already has is a no-op.
    pub fn set_subtask_text(
        &self,
        item_id: &str,
        subtask_id: &str,
        text: &str,
    ) -> Result<(), DocError> {
        let text = normalize_subtask_text(text)?;
        let map = self.find_item(item_id)?;
        let (list, nodes, at) = self.find_subtask(&map, subtask_id)?;
        let (raw, node) = &nodes[at];
        if node.text == text {
            return Ok(());
        }
        let next = Subtask {
            text,
            ..node.clone()
        };
        list.set(*raw, next.to_loro_value())?;
        self.subtasks_changed(item_id, &map);
        Ok(())
    }

    /// Tick or untick a subtask. Writing the state it already has is a
    /// no-op.
    pub fn set_subtask_done(
        &self,
        item_id: &str,
        subtask_id: &str,
        done: bool,
    ) -> Result<(), DocError> {
        let map = self.find_item(item_id)?;
        let (list, nodes, at) = self.find_subtask(&map, subtask_id)?;
        let (raw, node) = &nodes[at];
        if node.done == done {
            return Ok(());
        }
        let next = Subtask {
            done,
            ..node.clone()
        };
        list.set(*raw, next.to_loro_value())?;
        self.subtasks_changed(item_id, &map);
        Ok(())
    }

    /// Move a subtask so it ends at `index` of the item's subtasks
    /// (clamped to the end). A move to where it already is is a no-op.
    pub fn move_subtask(
        &self,
        item_id: &str,
        subtask_id: &str,
        index: usize,
    ) -> Result<(), DocError> {
        let map = self.find_item(item_id)?;
        let (list, nodes, at) = self.find_subtask(&map, subtask_id)?;
        let to = index.min(nodes.len() - 1);
        if to == at {
            return Ok(());
        }
        list.mov(nodes[at].0, nodes[to].0)?;
        self.subtasks_changed(item_id, &map);
        Ok(())
    }

    /// Delete a subtask.
    pub fn remove_subtask(&self, item_id: &str, subtask_id: &str) -> Result<(), DocError> {
        let map = self.find_item(item_id)?;
        let (list, nodes, at) = self.find_subtask(&map, subtask_id)?;
        list.delete(nodes[at].0, 1)?;
        self.subtasks_changed(item_id, &map);
        Ok(())
    }

    // ---------- attachments (`spec/attachments.md`) ----------

    /// Record an attachment on an item: write the `files` entry for a
    /// blob the host has **already uploaded** under `file_id` (upload
    /// first, reference second, so no other device ever sees an entry
    /// it cannot open). `file_id` is the host's random id (32 lowercase
    /// hex characters), `size` the plaintext length, `key` the
    /// `FILE_KEY_LEN`-byte key the blob is sealed under. The name is
    /// trimmed; an empty, overlong or control-bearing one is `Invalid`,
    /// as is an id this doc already holds. One commit, one undo step.
    pub fn attach_file(
        &self,
        item_id: &str,
        file_id: &str,
        name: &str,
        mime: &str,
        size: u64,
        key: &[u8],
    ) -> Result<(), DocError> {
        self.find_item(item_id)?;
        if !is_well_formed_id(file_id) {
            return Err(DocError::Invalid(format!("malformed file id: {file_id}")));
        }
        let files = self.files_map();
        // Marked for purge counts: the id is still the server's.
        if files.get(file_id).is_some() {
            return Err(DocError::Invalid(format!(
                "file already attached: {file_id}"
            )));
        }
        let key = <[u8; FILE_KEY_LEN]>::try_from(key)
            .map_err(|_| DocError::Invalid(format!("file key must be {FILE_KEY_LEN} bytes")))?;
        if i64::try_from(size).is_err() {
            return Err(DocError::Invalid("file size out of range".into()));
        }
        let entry = FileEntry {
            item: item_id.to_string(),
            file: ItemFile {
                id: file_id.to_string(),
                name: normalize_file_name(name)?,
                mime: normalize_file_mime(mime)?,
                size,
                created_at: now_millis(),
                created_by: self.author.clone(),
            },
            key,
            to_purge: None,
            destroy: false,
        };
        files.insert(file_id, entry.to_loro_value())?;
        self.inner.commit();
        self.files_changed(item_id);
        Ok(())
    }

    /// Rename an attachment. The entry is replaced whole (it is one
    /// atomic value); nothing else about it changes. Writing the name it
    /// already has is a no-op with no commit.
    pub fn rename_file(&self, file_id: &str, name: &str) -> Result<(), DocError> {
        let name = normalize_file_name(name)?;
        let mut entry = self
            .live_file_entry(file_id)
            .ok_or_else(|| DocError::Invalid(format!("no such file: {file_id}")))?;
        if entry.file.name == name {
            return Ok(());
        }
        entry.file.name = name;
        self.files_map().insert(file_id, entry.to_loro_value())?;
        self.inner.commit();
        self.files_changed(&entry.item);
        Ok(())
    }

    /// Remove an attachment, for good: mark its entry for purge, to be
    /// destroyed. It leaves every view at once and stays in the doc as
    /// the instruction to destroy its blob
    /// ([`files_to_purge`](Self::files_to_purge),
    /// [`files_to_destroy`](Self::files_to_destroy)), which any client
    /// can act on, so a removal made offline needs no later clean-up
    /// to find it. Never an undo step ([`FILE_REMOVE_ORIGIN`]): the
    /// bytes do not come back.
    pub fn remove_file(&self, file_id: &str) -> Result<(), DocError> {
        let mut entry = self
            .live_file_entry(file_id)
            .ok_or_else(|| DocError::Invalid(format!("no such file: {file_id}")))?;
        entry.to_purge = Some(now_millis());
        entry.destroy = true;
        self.files_map().insert(file_id, entry.to_loro_value())?;
        self.inner
            .commit_with(CommitOptions::new().origin(FILE_REMOVE_ORIGIN));
        self.files_changed(&entry.item);
        Ok(())
    }

    /// The ids of the entries marked for purge, in id order: blobs some
    /// client still has to remove on the server. A host that is
    /// online sends the `DELETE` for each (a destroying one for the ids
    /// in [`files_to_destroy`](Self::files_to_destroy), a tombstone for
    /// the rest) and passes the ones the server answered (2xx, or 404 /
    /// 410: already gone) to [`forget_files`](Self::forget_files).
    pub fn files_to_purge(&self) -> Vec<String> {
        self.file_entries()
            .into_iter()
            .filter(|e| e.to_purge.is_some())
            .map(|e| e.file.id)
            .collect()
    }

    /// The subset of [`files_to_purge`](Self::files_to_purge) whose
    /// removal was deliberate and permanent (`remove_file`, a hard
    /// delete), in id order: the server is asked to destroy these
    /// bytes at once. The rest (the release half of a cross-doc move,
    /// the sweep's ownerless entries) are only tombstoned, because an
    /// undo or a late reference can still want them back.
    pub fn files_to_destroy(&self) -> Vec<String> {
        self.file_entries()
            .into_iter()
            .filter(|e| e.to_purge.is_some() && e.destroy)
            .map(|e| e.file.id)
            .collect()
    }

    /// Delete the entries of `file_ids` whose blobs the server has
    /// tombstoned: the end of a purge. Only an entry still marked goes;
    /// one that is live again (an undo, a concurrent edit) or already
    /// gone (another device got there first) is skipped. A maintenance
    /// commit, never an undo step. Returns how many entries it deleted.
    pub fn forget_files(&self, file_ids: &[&str]) -> Result<usize, DocError> {
        let files = self.files_map();
        let mut forgotten = 0;
        for file_id in file_ids {
            if self
                .file_entry(file_id)
                .is_some_and(|e| e.to_purge.is_some())
            {
                files.delete(file_id)?;
                forgotten += 1;
            }
        }
        if forgotten > 0 {
            self.inner
                .commit_with(CommitOptions::new().origin(SWEEP_ORIGIN));
        }
        Ok(forgotten)
    }

    /// The sweep's doc half (`spec/attachments.md` "Garbage"): mark
    /// for purge every live entry whose owner item is not in the doc
    /// (one device attached while another hard-deleted the item) and
    /// whose `created_at` is before `created_before` (unix millis; the
    /// host passes a day ago, so an entry whose item is still on its
    /// way is left). The ordinary purge then takes their blobs. A
    /// maintenance commit, never an undo step, and no event: nothing
    /// showed these. Returns how many entries it marked.
    pub fn mark_ownerless_files(&self, created_before: i64) -> Result<usize, DocError> {
        let files = self.files_map();
        let now = now_millis();
        let mut marked = 0;
        for mut entry in self.file_entries() {
            if entry.to_purge.is_some()
                || entry.file.created_at >= created_before
                || self.find_item(&entry.item).is_ok()
            {
                continue;
            }
            entry.to_purge = Some(now);
            entry.destroy = false;
            files.insert(&entry.file.id, entry.to_loro_value())?;
            marked += 1;
        }
        if marked > 0 {
            self.inner
                .commit_with(CommitOptions::new().origin(SWEEP_ORIGIN));
            self.rebuild_file_index();
        }
        Ok(marked)
    }

    /// Every id the `files` container holds, in id order: live entries,
    /// marked ones, and ones this build cannot read (a newer shape).
    /// What the sweep subtracts from the server's rows to find the
    /// blobs no entry names, so an entry it does not understand still
    /// keeps its blob.
    pub fn stored_file_ids(&self) -> Vec<String> {
        let mut ids: Vec<String> = self.files_map().keys().map(|k| k.to_string()).collect();
        ids.sort();
        ids
    }

    /// The key an attachment's blob is sealed under, for the host to
    /// open what it downloads. `None` for an id with no live
    /// well-formed entry.
    pub fn file_key(&self, file_id: &str) -> Option<[u8; FILE_KEY_LEN]> {
        self.live_file_entry(file_id).map(|e| e.key)
    }

    /// The item a live attachment belongs to. The item itself may not
    /// exist: an entry can outlive its owner until the sweep.
    pub fn file_owner(&self, file_id: &str) -> Option<String> {
        self.file_index
            .lock()
            .expect("file index mutex poisoned")
            .owner
            .get(file_id)
            .cloned()
    }

    /// Move an item. Same-list: a `mov` on the list's order container
    /// (placement preserved). Cross-list: fresh placement, one atomic
    /// `location` write, entry insert in the target order, best-effort
    /// entry removal from the source order — all in one commit (one
    /// undo step). `target_index` addresses the open projection for
    /// open items and the full resolved order for done/binned items.
    pub fn move_item(
        &self,
        item_id: &str,
        target_list_id: &str,
        target_index: usize,
    ) -> Result<(), DocError> {
        self.assert_list_exists(target_list_id)?;
        let map = self.find_item(item_id)?;
        let (cur_list, located_in, is_open) = {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            let m = guard
                .meta
                .get(item_id)
                .ok_or_else(|| DocError::ItemNotFound(item_id.to_string()))?;
            (m.list_id.clone(), m.located_in.clone(), m.open)
        };
        if located_in == target_list_id {
            if target_list_id == LIST_INBOX {
                // Inbox is a queue with no manual order
                // (`spec/inbox-plan.md`).
                return Err(DocError::Invalid("Inbox can't be reordered".into()));
            }
            self.reorder_in_list(item_id, &map, target_list_id, target_index, is_open)
        } else {
            self.move_across_lists(
                item_id,
                &map,
                &cur_list,
                target_list_id,
                target_index,
                is_open,
            )
        }
    }

    fn reorder_in_list(
        &self,
        item_id: &str,
        map: &LoroMap,
        list_id: &str,
        target_index: usize,
        is_open: bool,
    ) -> Result<(), DocError> {
        let (from, to, open_plan) = {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            let Some(from) = guard.canonical_raw_pos(list_id, item_id) else {
                // Fallback-tail item (no visible entry): re-place it
                // with a fresh entry instead of a mov.
                drop(guard);
                return self.replace_entry(item_id, map, list_id, target_index, is_open);
            };
            // Anchor over the projection the caller's index speaks
            // about (open for open items, full resolved order for
            // hidden ones), excluding the moving item.
            let plan = guard.plan_target(list_id, target_index, is_open, Some(item_id));
            // `raw_pos` is an insert-before position; a `mov` of an
            // earlier element shifts everything after it left by one.
            let to = if plan.raw_pos > from {
                plan.raw_pos.saturating_sub(1)
            } else {
                plan.raw_pos
            };
            (from, to, plan.open_pos)
        };
        if from == to {
            return Ok(());
        }
        self.order_list(list_id).mov(from, to)?;
        self.inner.commit();
        let open_index = {
            let mut guard = self.item_index.lock().expect("item index mutex poisoned");
            if let Some(raw) = guard.raw_orders.get_mut(list_id) {
                let e = raw.remove(from);
                raw.insert(to.min(raw.len()), e);
            }
            if !is_open {
                None
            } else {
                match open_plan {
                    Some(pos) => {
                        guard.splice_open_in(list_id, item_id, pos);
                        guard
                            .open_by_list
                            .get(list_id)
                            .and_then(|arr| arr.iter().position(|x| x == item_id))
                    }
                    None => {
                        let open = guard.refresh_open(list_id);
                        open.iter().position(|x| x == item_id)
                    }
                }
            }
        };
        self.push_event(AppEvent::ItemMoved {
            id: item_id.to_string(),
            open_index,
        });
        Ok(())
    }

    /// Re-place an item inside its own list with a fresh placement +
    /// entry. Used when a same-list move targets a fallback-tail item
    /// (its canonical entry was lost); functionally a cross-list move
    /// whose source and target coincide.
    fn replace_entry(
        &self,
        item_id: &str,
        map: &LoroMap,
        list_id: &str,
        target_index: usize,
        is_open: bool,
    ) -> Result<(), DocError> {
        let placement = new_id();
        map.insert(
            KEY_LOCATION,
            Location {
                list_id: list_id.to_string(),
                placement_id: placement.clone(),
            }
            .encode()
            .as_str(),
        )?;
        let raw_pos = self
            .plan_target(list_id, target_index, is_open, Some(item_id))
            .raw_pos;
        let order = self.order_list(list_id);
        let entry = OrderEntry {
            item_id: item_id.to_string(),
            placement_id: placement.clone(),
        };
        if raw_pos >= order.len() {
            order.push(entry.encode().as_str())?;
        } else {
            order.insert(raw_pos, entry.encode().as_str())?;
        }
        self.inner.commit();
        let open_index = {
            let mut guard = self.item_index.lock().expect("item index mutex poisoned");
            if let Some(m) = guard.meta.get_mut(item_id) {
                m.placement_id = placement;
            }
            let raw = guard.raw_orders.entry(list_id.to_string()).or_default();
            let at = raw_pos.min(raw.len());
            raw.insert(at, Some(entry));
            // Rare path — a full refresh also recomputes the visible
            // count now that a tail item became entry-backed.
            let open = guard.refresh_open(list_id);
            if is_open {
                open.iter().position(|x| x == item_id)
            } else {
                None
            }
        };
        self.push_event(AppEvent::ItemMoved {
            id: item_id.to_string(),
            open_index,
        });
        Ok(())
    }

    fn move_across_lists(
        &self,
        item_id: &str,
        map: &LoroMap,
        cur_list: &str,
        target_list_id: &str,
        target_index: usize,
        is_open: bool,
    ) -> Result<(), DocError> {
        let placement = new_placement(target_list_id);
        let created_at = read_i64(map, KEY_CREATED_AT).unwrap_or(0);
        write_location(map, target_list_id, &placement)?;
        // A deliberate arrival in Inbox goes to the end of the queue
        // (`spec/inbox-plan.md`): stamp `inbox_at`, write no entry, and
        // ignore the requested index.
        let queued = target_list_id == LIST_INBOX;
        let inbox_at = if queued {
            let now = now_millis();
            map.insert(KEY_INBOX_AT, now)?;
            Some(now)
        } else {
            read_i64(map, KEY_INBOX_AT)
        };
        // The workflow register is list-agnostic and rides along with
        // the item across lists (`spec/data-model.md`); nothing to clear.
        let (plan, src_positions, was_visible) = {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            (
                guard.plan_target(target_list_id, target_index, is_open, None),
                guard.entry_positions(cur_list, item_id),
                guard.canonical_raw_pos(cur_list, item_id).is_some(),
            )
        };
        let raw_pos = plan.raw_pos;
        let entry = OrderEntry {
            item_id: item_id.to_string(),
            placement_id: placement.clone(),
        };
        if !queued {
            let target_order = self.order_list(target_list_id);
            if raw_pos >= target_order.len() {
                target_order.push(entry.encode().as_str())?;
            } else {
                target_order.insert(raw_pos, entry.encode().as_str())?;
            }
        }
        // Best-effort cleanup: drop every entry for this item from the
        // source order (canonical + any stale duplicates).
        let src_order = self.order_list(cur_list);
        for p in src_positions.iter().rev() {
            src_order.delete(*p, 1)?;
        }
        self.inner.commit();
        let open_index = {
            let mut guard = self.item_index.lock().expect("item index mutex poisoned");
            guard.set_meta(
                item_id,
                ItemMeta {
                    list_id: target_list_id.to_string(),
                    located_in: target_list_id.to_string(),
                    placement_id: placement,
                    open: is_open,
                    event: is_event(map),
                    dated: is_dated(map),
                    created_at,
                    inbox_at,
                },
            );
            if let Some(raw) = guard.raw_orders.get_mut(cur_list) {
                for p in src_positions.iter().rev() {
                    if *p < raw.len() {
                        raw.remove(*p);
                    }
                }
            }
            if was_visible && is_open {
                guard.bump_visible(cur_list, -1);
            }
            if !queued {
                let raw = guard
                    .raw_orders
                    .entry(target_list_id.to_string())
                    .or_default();
                let at = raw_pos.min(raw.len());
                raw.insert(at, Some(entry));
                if is_open {
                    guard.bump_visible(target_list_id, 1);
                }
            }
            if !is_open {
                None
            } else {
                guard.splice_open_out(cur_list, item_id);
                match plan.open_pos {
                    Some(pos) if !queued => {
                        guard.splice_open_in(target_list_id, item_id, pos);
                        guard
                            .open_by_list
                            .get(target_list_id)
                            .and_then(|arr| arr.iter().position(|x| x == item_id))
                    }
                    _ => {
                        let open = guard.refresh_open(target_list_id);
                        open.iter().position(|x| x == item_id)
                    }
                }
            }
        };
        self.push_event(AppEvent::ItemListChanged {
            id: item_id.to_string(),
            list_id: target_list_id.to_string(),
            open_index,
        });
        Ok(())
    }

    /// Resolve a target index against `list_id`'s projection: the raw
    /// container position for the entry write, plus — when derivable
    /// without a walk — the exact open splice position. See
    /// [`ProjectionIndex::plan_target`].
    fn plan_target(
        &self,
        list_id: &str,
        target_index: usize,
        is_open: bool,
        exclude: Option<&str>,
    ) -> TargetPlan {
        let guard = self.item_index.lock().expect("item index mutex poisoned");
        guard.plan_target(list_id, target_index, is_open, exclude)
    }

    /// Convenience toggle over the workflow ladder: `done == true` is the
    /// Done transition; `done == false` is **un-done** — a plain write of
    /// the open lane the item was closed from, Backlog when the register
    /// names none (`spec/data-model.md` "Set lifecycle"), applied only to
    /// items whose resolved lifecycle is currently closed (Done or
    /// Cancelled), so it never moves a Todo/In Progress/Review item.
    pub fn set_item_done(&self, item_id: &str, done: bool) -> Result<(), DocError> {
        self.set_items_done(&[item_id], done)
    }

    /// Bulk [`set_item_done`](Self::set_item_done): one commit, one shared
    /// `now`. Surgical below `BULK_LIFECYCLE_EVENT_THRESHOLD`: work is
    /// proportional to the touched items' lists, never total doc size.
    /// At/above the threshold it falls back to one rebuild + diff.
    pub fn set_items_done(&self, item_ids: &[&str], done: bool) -> Result<(), DocError> {
        let write = if done {
            LifecycleWrite::Set(ItemLifecycle::Done)
        } else {
            LifecycleWrite::UnDone
        };
        self.set_items_lifecycle_impl(item_ids, write)
    }

    /// Convenience toggle over the bin mask: `binned == true` is the
    /// Binned transition (mask set, workflow register preserved for
    /// restore); `binned == false` is **restore** — clear the mask only,
    /// revealing the preserved workflow state (which may itself be Done).
    pub fn set_item_binned(&self, item_id: &str, binned: bool) -> Result<(), DocError> {
        self.set_items_binned(&[item_id], binned)
    }

    /// Bulk [`set_item_binned`](Self::set_item_binned): one commit, one
    /// shared `now`. Surgical / bulk-fallback split as `set_items_done`.
    pub fn set_items_binned(&self, item_ids: &[&str], binned: bool) -> Result<(), DocError> {
        let write = if binned {
            LifecycleWrite::Set(ItemLifecycle::Binned)
        } else {
            LifecycleWrite::Restore
        };
        self.set_items_lifecycle_impl(item_ids, write)
    }

    /// Move one item to a target [`ItemLifecycle`] in a single commit,
    /// writing the workflow register / bin mask (plus reflection stamps)
    /// per the transition table in `spec/data-model.md`. This is the
    /// primitive the board uses; the `done`/`bin`/`restore` helpers are
    /// convenience wrappers over it.
    pub fn set_item_lifecycle(
        &self,
        item_id: &str,
        lifecycle: ItemLifecycle,
    ) -> Result<(), DocError> {
        self.set_items_lifecycle(&[item_id], lifecycle)
    }

    /// Bulk [`set_item_lifecycle`]: move many items to the same target
    /// lifecycle in one commit (one shared `now`). Surgical below
    /// `BULK_LIFECYCLE_EVENT_THRESHOLD`, rebuild+diff at/above it.
    pub fn set_items_lifecycle(
        &self,
        item_ids: &[&str],
        lifecycle: ItemLifecycle,
    ) -> Result<(), DocError> {
        self.set_items_lifecycle_impl(item_ids, LifecycleWrite::Set(lifecycle))
    }

    /// Shared driver behind every lifecycle mutation: resolve all ids up
    /// front (an unknown id aborts before any write), apply the
    /// transition with one shared `now`, prune Focus on close, commit
    /// once, and emit per-item events (or the bulk rebuild + diff).
    fn set_items_lifecycle_impl(
        &self,
        item_ids: &[&str],
        write: LifecycleWrite,
    ) -> Result<(), DocError> {
        if item_ids.is_empty() {
            return Ok(());
        }
        assert_unique_item_ids(item_ids)?;
        let pre_items = (item_ids.len() >= BULK_LIFECYCLE_EVENT_THRESHOLD)
            .then(|| self.iter_items().collect::<Vec<ItemView>>());
        let maps: Vec<(&str, LoroMap)> = item_ids
            .iter()
            .map(|id| self.find_item(id).map(|map| (*id, map)))
            .collect::<Result<_, _>>()?;
        let now = now_millis();
        let mut changed: Vec<(&str, LoroMap)> = Vec::new();
        for (item_id, map) in maps {
            if apply_lifecycle_write(&map, write, now)? {
                changed.push((item_id, map));
            }
        }
        if changed.is_empty() {
            return Ok(());
        }
        // Focus self-compacts on close: a Done or Cancelled transition
        // removes the item's focus ref(s) in the *same* commit
        // (`spec/focus.md`). This is the one lifecycle transition that
        // touches a second container — a closed focus ref renders nothing,
        // so Focus stays finite without relying on the unwired
        // `reconcile()`. Binned is left to the sweep.
        let closes = matches!(
            write,
            LifecycleWrite::Set(ItemLifecycle::Done)
                | LifecycleWrite::Set(ItemLifecycle::Cancelled)
        );
        let focus_removed = if closes {
            let closed_ids: HashSet<String> =
                changed.iter().map(|(id, _)| id.to_string()).collect();
            self.prune_focus_refs(&closed_ids)
        } else {
            0
        };
        self.inner.commit();
        if focus_removed > 0 {
            self.push_event(AppEvent::FocusChanged);
        }
        if let Some(pre) = pre_items {
            self.rebuild_index();
            self.emit_item_diffs(&pre);
            return Ok(());
        }
        for (item_id, map) in changed {
            let open_index = self.sync_item_openness(item_id, &map);
            let (state, lifecycle_at) = workflow_of(&map);
            self.push_event(AppEvent::ItemLifecycleChanged {
                id: item_id.to_string(),
                state,
                lifecycle_at,
                started_at: read_i64(&map, KEY_STARTED_AT),
                done_at: read_i64(&map, KEY_DONE_AT),
                binned_at: read_i64(&map, KEY_BINNED_AT),
                open_index,
            });
        }
        Ok(())
    }

    // ---------- mutations: focus (`spec/focus.md`) ----------

    /// Add a reference to `item_id` in the Focus lens at visible position
    /// `index` (`usize::MAX` appends), one commit. No-ops if the item is
    /// already focused (does *not* move-to-top) or is not Open (a closed /
    /// binned item cannot be focused). Errors if the item is unknown.
    /// Folds a dead-ref sweep into the same commit.
    pub fn add_to_focus(&self, item_id: &str, index: usize) -> Result<(), DocError> {
        let open = {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            match guard.meta.get(item_id) {
                None => return Err(DocError::ItemNotFound(item_id.to_string())),
                Some(m) => m.open,
            }
        };
        let scan = self.scan_focus();
        if scan.contains(item_id) {
            return Ok(());
        }
        if !open {
            return Ok(());
        }
        self.insert_focus_entry(scan, FocusRef::local(item_id), index)
    }

    /// Add a **foreign** FocusRef — `doc_id:item_id`, an item in another
    /// doc the account can open — at entry position `index`, one commit.
    /// This doc cannot check the item exists or is Open; the host layer
    /// that resolved it is responsible for that, and for pruning the ref
    /// (via [`remove_from_focus`](Self::remove_from_focus)) when the item
    /// closes or the doc is left. No-op if `item_id` is already focused
    /// in either form. `doc_id` must be non-empty and colon-free.
    pub fn add_foreign_to_focus(
        &self,
        doc_id: &str,
        item_id: &str,
        index: usize,
    ) -> Result<(), DocError> {
        if doc_id.is_empty() || doc_id.contains(':') {
            return Err(DocError::Invalid(format!("focus doc id `{doc_id}`")));
        }
        if item_id.is_empty() || item_id.contains(':') {
            return Err(DocError::Invalid(format!("focus item id `{item_id}`")));
        }
        let scan = self.scan_focus();
        if scan.contains(item_id) {
            return Ok(());
        }
        self.insert_focus_entry(scan, FocusRef::foreign(doc_id, item_id), index)
    }

    /// Sweep `scan.dead_idx`, then insert `r` at entry position `index`
    /// (past-end appends), commit, emit `FocusChanged`.
    fn insert_focus_entry(
        &self,
        scan: FocusScan,
        r: FocusRef,
        index: usize,
    ) -> Result<(), DocError> {
        let focus = self.focus_list();
        for &i in scan.dead_idx.iter().rev() {
            focus.delete(i, 1)?;
        }
        // After the sweep the container holds exactly the entries, so
        // raw position == entry position.
        let new_len = scan.entries.len();
        let at = index.min(new_len);
        let encoded = r.encode();
        if at >= new_len {
            focus.push(encoded.as_str())?;
        } else {
            focus.insert(at, encoded.as_str())?;
        }
        self.inner.commit();
        self.push_event(AppEvent::FocusChanged);
        Ok(())
    }

    /// Batch form of [`add_to_focus`](Self::add_to_focus): prepend a
    /// FocusRef for each of `item_ids` to the **top** of the Focus lens,
    /// in the given order, in a **single commit** — newly-focused items
    /// surface first ("what am I working on now", ordered top-down). Items
    /// that are unknown, not Open, already focused, or repeated within
    /// `item_ids` are skipped (each a no-op, mirroring the single-item
    /// form — unlike the bulk lifecycle paths, an unknown id does not abort
    /// the batch). Folds one dead-ref sweep into the same commit and emits
    /// at most one `FocusChanged`. Backs multi-select "add to focus".
    pub fn add_to_focus_many(&self, item_ids: &[&str]) -> Result<(), DocError> {
        if item_ids.is_empty() {
            return Ok(());
        }
        let scan = self.scan_focus();
        // Seed the "already present" set with the currently-visible refs so
        // the filter dedups against Focus *and* against repeats within
        // `item_ids` (first occurrence wins) in one pass.
        let mut present: HashSet<String> = scan.entries.iter().map(|r| r.item_id.clone()).collect();
        let to_add: Vec<&str> = {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            item_ids
                .iter()
                .copied()
                .filter(|id| {
                    guard.meta.get(*id).is_some_and(|m| m.open) && present.insert((*id).to_string())
                })
                .collect()
        };
        let swept = !scan.dead_idx.is_empty();
        if to_add.is_empty() && !swept {
            return Ok(());
        }
        let focus = self.focus_list();
        for &i in scan.dead_idx.iter().rev() {
            focus.delete(i, 1)?;
        }
        // After the sweep the container holds exactly the entries, so
        // inserting from index 0 upward prepends the batch to the top while
        // preserving `item_ids` order (to_add[0] ends up first).
        for (offset, id) in to_add.iter().enumerate() {
            focus.insert(offset, FocusRef::local(id).encode().as_str())?;
        }
        self.inner.commit();
        self.push_event(AppEvent::FocusChanged);
        Ok(())
    }

    /// Remove `item_id`'s reference(s) from the Focus lens, one commit.
    /// The item itself is untouched. No-op (no commit) when the item has
    /// no ref and there is no garbage to sweep. Folds a dead-ref sweep in.
    pub fn remove_from_focus(&self, item_id: &str) -> Result<(), DocError> {
        let target: HashSet<String> = std::iter::once(item_id.to_string()).collect();
        let removed = self.prune_focus_refs(&target);
        if removed == 0 {
            return Ok(());
        }
        self.inner.commit();
        self.push_event(AppEvent::FocusChanged);
        Ok(())
    }

    /// Batch form of [`remove_from_focus`](Self::remove_from_focus):
    /// remove the ref(s) of every id in `item_ids` from the Focus lens in
    /// a **single commit**. The items themselves are untouched. No-op (no
    /// commit) when nothing matched and there was no garbage to sweep.
    /// Folds the dead-ref sweep in.
    pub fn remove_from_focus_many(&self, item_ids: &[&str]) -> Result<(), DocError> {
        if item_ids.is_empty() {
            return Ok(());
        }
        let target: HashSet<String> = item_ids.iter().map(|s| s.to_string()).collect();
        let removed = self.prune_focus_refs(&target);
        if removed == 0 {
            return Ok(());
        }
        self.inner.commit();
        self.push_event(AppEvent::FocusChanged);
        Ok(())
    }

    /// Reorder `item_id`'s reference to visible position `index` within
    /// the Focus lens, one commit. No-op when the item is not focused (and
    /// nothing was swept). Folds a dead-ref sweep in first.
    pub fn move_in_focus(&self, item_id: &str, index: usize) -> Result<(), DocError> {
        let scan = self.scan_focus();
        let focus = self.focus_list();
        for &i in scan.dead_idx.iter().rev() {
            focus.delete(i, 1)?;
        }
        // After the sweep, positions align with `entries`.
        let swept = !scan.dead_idx.is_empty();
        let commit_sweep = |doc: &Self| {
            doc.inner.commit();
            doc.push_event(AppEvent::FocusChanged);
        };
        let Some(from) = scan.position(item_id) else {
            if swept {
                commit_sweep(self);
            }
            return Ok(());
        };
        let to = index.min(scan.entries.len().saturating_sub(1));
        if from == to {
            if swept {
                commit_sweep(self);
            }
            return Ok(());
        }
        focus.mov(from, to)?;
        self.inner.commit();
        self.push_event(AppEvent::FocusChanged);
        Ok(())
    }

    // ---------- reads: focus ----------

    /// Visible **local** Focus item ids in curated order (Open, deduped).
    /// Foreign entries are skipped; see [`focus_entries`](Self::focus_entries)
    /// for the full lens.
    pub fn focus_refs(&self) -> Vec<String> {
        self.scan_focus().visible_item_ids()
    }

    /// Every live Focus entry in curated order: local refs to Open items
    /// and every well-formed foreign ref (`doc_id` set), deduped by item
    /// id. This is the order `add_to_focus` / `move_in_focus` indices
    /// address. The host resolves and filters the foreign entries.
    pub fn focus_entries(&self) -> Vec<FocusRef> {
        self.scan_focus().entries
    }

    /// The Focus lens as an ordered `Vec<ItemView>` — the projection in
    /// `spec/focus.md`. Pure; never mutates.
    pub fn focus_view(&self) -> Vec<ItemView> {
        self.focus_refs()
            .into_iter()
            .filter_map(|id| self.get_item(&id))
            .collect()
    }

    /// Refresh the index after an item's lifecycle, date or event flag
    /// changed. Returns the item's open index within its list (`None`
    /// when hidden: closed, binned, or a dated item of Inbox). Hiding is an O(open) splice; a restore recomputes the
    /// list's projection to find the re-entry position.
    fn sync_item_openness(&self, item_id: &str, map: &LoroMap) -> Option<usize> {
        let mut guard = self.item_index.lock().expect("item index mutex poisoned");
        let (list_id, was_open, open_now) =
            guard.set_flags(item_id, is_open(map), is_event(map), is_dated(map))?;
        if !open_now {
            // Its entry (if any) stays put but stops counting as an
            // open visible entry.
            if was_open && guard.canonical_raw_pos(&list_id, item_id).is_some() {
                guard.bump_visible(&list_id, -1);
            }
            guard.splice_open_out(&list_id, item_id);
            return None;
        }
        if was_open {
            // open → open (no transition): position unchanged.
            return guard
                .open_by_list
                .get(&list_id)
                .and_then(|arr| arr.iter().position(|x| x == item_id));
        }
        let open = guard.refresh_open(&list_id);
        open.iter().position(|x| x == item_id)
    }

    pub fn delete_binned(&self, item_id: &str) -> Result<(), DocError> {
        self.delete_binned_items(&[item_id])
    }

    /// Hard-delete the subset of binned items identified by `item_ids`
    /// in one commit. Errors if any id is not currently binned.
    /// Deletes the item map from `items` and best-effort removes the
    /// item's entries from its located order container. The items'
    /// attachments are marked for purge (`files_to_purge`).
    pub fn delete_binned_items(&self, item_ids: &[&str]) -> Result<(), DocError> {
        if item_ids.is_empty() {
            return Ok(());
        }
        assert_unique_item_ids(item_ids)?;
        for item_id in item_ids {
            let map = self.find_item(item_id)?;
            if read_i64(&map, KEY_BINNED_AT).is_none() {
                return Err(DocError::NotBinned);
            }
        }
        self.hard_delete_items(item_ids)
    }

    /// Hard-deletes every binned item. Returns how many were removed.
    pub fn empty_bin(&self) -> Result<usize, DocError> {
        let binned: Vec<String> = self
            .iter_items()
            .filter(|i| i.is_binned())
            .map(|i| i.id)
            .collect();
        if binned.is_empty() {
            return Ok(0);
        }
        let refs: Vec<&str> = binned.iter().map(String::as_str).collect();
        self.hard_delete_items(&refs)?;
        Ok(binned.len())
    }

    /// The Bin's hard delete: permanent, so the undo history goes too.
    fn hard_delete_items(&self, item_ids: &[&str]) -> Result<(), DocError> {
        self.remove_items(item_ids, true)
    }

    /// Shared removal path: remove item maps and their order entries
    /// and mark their attachments for purge in one commit, then update the index and emit `ItemRemoved`s.
    /// `permanent` also drops the undo history (a hard delete); without
    /// it the commit is an ordinary undo step (`release_items`).
    /// Callers have already validated the ids.
    fn remove_items(&self, item_ids: &[&str], permanent: bool) -> Result<(), DocError> {
        // Entry positions + visibility per item, gathered before any
        // mutation. `per_item` rows are (item_id, list_id, was_visible).
        type PerItem = Vec<(String, String, bool)>;
        let (per_list, per_item): (HashMap<String, Vec<usize>>, PerItem) = {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            let mut acc: HashMap<String, Vec<usize>> = HashMap::new();
            let mut per_item = Vec::with_capacity(item_ids.len());
            for item_id in item_ids {
                let Some(m) = guard.meta.get(*item_id) else {
                    continue;
                };
                acc.entry(m.list_id.clone())
                    .or_default()
                    .extend(guard.entry_positions(&m.list_id, item_id));
                per_item.push((
                    (*item_id).to_string(),
                    m.list_id.clone(),
                    m.listed() && guard.canonical_raw_pos(&m.list_id, item_id).is_some(),
                ));
            }
            for positions in acc.values_mut() {
                positions.sort_unstable();
                positions.dedup();
            }
            (acc, per_item)
        };
        // The items' attachments are marked for purge in the same
        // commit (`spec/attachments.md` "Mutations"): the entries stay
        // as the instruction to tombstone their blobs.
        let file_ids: Vec<String> = {
            let guard = self.file_index.lock().expect("file index mutex poisoned");
            item_ids
                .iter()
                .filter_map(|id| guard.by_item.get(*id))
                .flatten()
                .map(|f| f.id.clone())
                .collect()
        };
        let items = self.items();
        for item_id in item_ids {
            items.delete(item_id)?;
        }
        for (list_id, positions) in &per_list {
            let order = self.order_list(list_id);
            for p in positions.iter().rev() {
                order.delete(*p, 1)?;
            }
        }
        let files = self.files_map();
        let now = now_millis();
        for file_id in &file_ids {
            if let Some(mut entry) = self.file_entry(file_id) {
                entry.to_purge = Some(now);
                // A hard delete is permanent, a release can be undone.
                entry.destroy = permanent;
                files.insert(file_id, entry.to_loro_value())?;
            }
        }
        self.inner.commit();
        if !file_ids.is_empty() {
            self.rebuild_file_index();
        }
        // A hard delete is permanent: drop the session's undo / redo
        // history so neither the delete nor the steps before it can
        // resurrect the item.
        if permanent {
            self.rearm_undo();
        }
        {
            let mut guard = self.item_index.lock().expect("item index mutex poisoned");
            for item_id in item_ids {
                guard.remove_item(item_id);
            }
            for (list_id, positions) in &per_list {
                if let Some(raw) = guard.raw_orders.get_mut(list_id) {
                    for p in positions.iter().rev() {
                        if *p < raw.len() {
                            raw.remove(*p);
                        }
                    }
                }
            }
            // Removals are exact: splice out of the open arrays and
            // drop visible counts — no projection walk needed.
            for (item_id, list_id, was_visible) in &per_item {
                guard.splice_open_out(list_id, item_id);
                if *was_visible {
                    guard.bump_visible(list_id, -1);
                }
            }
        }
        for item_id in item_ids {
            self.push_event(AppEvent::ItemRemoved {
                id: (*item_id).to_string(),
            });
        }
        Ok(())
    }

    // ---------- mutations: lists ----------

    pub fn add_list(&self, name: &str) -> Result<String, DocError> {
        let name = name.trim();
        if name.is_empty() {
            return Err(DocError::Invalid("list name is empty".into()));
        }
        let id = new_id();
        let lists = self.lists();
        let map = lists.push_container(LoroMap::new())?;
        let now = now_millis();
        map.insert(KEY_ID, id.as_str())?;
        map.insert(KEY_NAME, name)?;
        map.insert(KEY_CREATED_AT, now)?;
        self.inner.commit();
        // A fresh id: no item can be located in it yet, so no orphan
        // folds back out of Inbox.
        self.item_index
            .lock()
            .expect("item index mutex poisoned")
            .live_lists
            .insert(id.clone());
        let index = self
            .visible_list_index(&id)
            .ok_or_else(|| DocError::ListNotFound(id.clone()))?;
        self.push_event(AppEvent::ListAdded {
            id: id.clone(),
            name: name.to_string(),
            created_at: now,
            archived_at: None,
            parent: None,
            index,
        });
        Ok(id)
    }

    /// Commit a display-setting write under `VIEW_ORIGIN`, keeping it
    /// off the undo stack.
    fn commit_view(&self) {
        self.inner
            .commit_with(CommitOptions::new().origin(VIEW_ORIGIN));
    }

    /// Name (`Some`, trimmed, non-empty) or un-name (`None` / blank) the
    /// doc. One commit; a no-op when unchanged. The name is doc content
    /// (it rides the settings map, encrypted like everything else), so
    /// every member sees it. See `KEY_DOC_NAME`.
    pub fn set_doc_name(&self, name: Option<&str>) -> Result<(), DocError> {
        let settings = self.settings_map();
        let next = name.map(str::trim).filter(|n| !n.is_empty());
        if read_string(&settings, KEY_DOC_NAME).as_deref() == next {
            return Ok(());
        }
        match next {
            Some(n) => settings.insert(KEY_DOC_NAME, n)?,
            None => settings.delete(KEY_DOC_NAME)?,
        }
        self.inner.commit();
        self.push_event(settings_changed(&settings_view(&settings)));
        Ok(())
    }

    /// Hide (`true`) or show (`false`) `doc_id` on the merged calendar
    /// lens. A personal preference stored on the Home doc
    /// (`KEY_CALENDAR_HIDDEN_DOCS`); the list is deduped and the key is
    /// deleted once empty. One commit; a no-op when already in the
    /// requested state. `doc_id` is not validated: the core holds no doc
    /// registry, and a stale id is harmless.
    pub fn set_calendar_doc_hidden(&self, doc_id: &str, hidden: bool) -> Result<(), DocError> {
        let doc_id = doc_id.trim();
        if doc_id.is_empty() {
            return Err(DocError::Invalid("empty doc id".into()));
        }
        let settings = self.settings_map();
        let mut ids = read_string_list(&settings, KEY_CALENDAR_HIDDEN_DOCS);
        let present = ids.iter().any(|d| d == doc_id);
        if present == hidden {
            return Ok(());
        }
        if hidden {
            ids.push(doc_id.to_string());
        } else {
            ids.retain(|d| d != doc_id);
        }
        if ids.is_empty() {
            settings.delete(KEY_CALENDAR_HIDDEN_DOCS)?;
        } else {
            settings.insert(KEY_CALENDAR_HIDDEN_DOCS, ids)?;
        }
        self.commit_view();
        self.push_event(settings_changed(&settings_view(&settings)));
        Ok(())
    }

    pub fn rename_list(&self, list_id: &str, name: &str) -> Result<(), DocError> {
        if is_reserved_list(list_id) {
            return Err(DocError::CannotRenameBuiltin(list_id.into()));
        }
        let name = name.trim();
        let (_, map) = self.find_list(list_id)?;
        map.insert(KEY_NAME, name)?;
        self.inner.commit();
        self.push_event(AppEvent::ListRenamed {
            id: list_id.to_string(),
            name: name.to_string(),
        });
        Ok(())
    }

    /// Set or clear a user-created list's display icon. `icon` is stored
    /// verbatim as a whole grapheme string (an emoji); a trimmed-empty
    /// value clears it (so clients fall back to the built-in glyph).
    /// No-op when the resulting value matches the current one, so repeat
    /// saves don't emit phantom events or undo steps. The reserved lists
    /// (`inbox`, `events`) have no ListMeta row, so they cannot carry an
    /// icon.
    pub fn set_list_icon(&self, list_id: &str, icon: &str) -> Result<(), DocError> {
        if is_reserved_list(list_id) {
            return Err(DocError::CannotRenameBuiltin(list_id.into()));
        }
        let (_, map) = self.find_list(list_id)?;
        let trimmed = icon.trim();
        let next: Option<String> = if trimmed.is_empty() {
            None
        } else {
            Some(trimmed.to_string())
        };
        let current = read_string(&map, KEY_ICON).filter(|s| !s.is_empty());
        if current.as_deref() == next.as_deref() {
            return Ok(());
        }
        match &next {
            Some(s) => map.insert(KEY_ICON, s.as_str())?,
            None => {
                map.delete(KEY_ICON)?;
            }
        }
        self.inner.commit();
        self.push_event(AppEvent::ListIconChanged {
            id: list_id.to_string(),
            icon: next,
        });
        Ok(())
    }

    /// Save (`Some`) or clear (`None`) a list's default view — the lens
    /// a client renders it in when it has no local override of its own
    /// (`spec/board.md`). The whole view is one encoded scalar register,
    /// so a concurrent save on another device replaces it atomically.
    ///
    /// Works for the reserved `inbox` too: it has no ListMeta row, so its
    /// default is written to the doc-level settings map instead and
    /// surfaces as a `SettingsChanged` event rather than
    /// `ListDefaultViewChanged`. No-op when the value is unchanged, so
    /// re-saving the same view emits no phantom event. Never an undo step
    /// (`VIEW_ORIGIN`).
    pub fn set_default_view(
        &self,
        list_id: &str,
        view: Option<DefaultView>,
    ) -> Result<(), DocError> {
        if list_id == LIST_INBOX {
            let settings = self.settings_map();
            if read_default_view(&settings, KEY_INBOX_VIEW) == view {
                return Ok(());
            }
            match view {
                Some(v) => settings.insert(KEY_INBOX_VIEW, v.encode())?,
                None => {
                    settings.delete(KEY_INBOX_VIEW)?;
                }
            }
            self.commit_view();
            self.push_event(settings_changed(&settings_view(&settings)));
            return Ok(());
        }
        let (_, map) = self.find_list(list_id)?;
        if read_default_view(&map, KEY_VIEW) == view {
            return Ok(());
        }
        match view {
            Some(v) => map.insert(KEY_VIEW, v.encode())?,
            None => {
                map.delete(KEY_VIEW)?;
            }
        }
        self.commit_view();
        self.push_event(AppEvent::ListDefaultViewChanged {
            id: list_id.to_string(),
            view,
        });
        Ok(())
    }

    /// Archive (`true`) or unarchive (`false`) a user-created list —
    /// the user-facing removal from the active workspace
    /// (`spec/data-model.md` "Archived lists"). Metadata-only: writes or
    /// deletes the ListMeta `archived_at` register and touches nothing
    /// else — no item, order, lifecycle, or Focus mutation. Re-applying
    /// the current state is a no-op (no commit, no event). Refuses for
    /// the reserved `inbox` and `events`.
    pub fn set_list_archived(&self, list_id: &str, archived: bool) -> Result<(), DocError> {
        if is_reserved_list(list_id) {
            return Err(DocError::CannotDeleteBuiltin(list_id.into()));
        }
        let (_, map) = self.find_list(list_id)?;
        let current = read_i64(&map, KEY_ARCHIVED_AT);
        if current.is_some() == archived {
            return Ok(());
        }
        let pre = self.all_lists();
        if archived {
            map.insert(KEY_ARCHIVED_AT, now_millis())?;
        } else {
            map.delete(KEY_ARCHIVED_AT)?;
        }
        self.inner.commit();
        // A diff, not one event: archiving a parent moves its children
        // to top level (`spec/nested-lists-plan.md`), and each says so.
        self.emit_list_diff(&pre);
        Ok(())
    }

    /// Place a list in the sidebar tree (`spec/nested-lists-plan.md`
    /// "Writes"): under `parent` (`None`: top level), directly above the
    /// sibling `before` in that group (`None`: the group's end). The flat
    /// move and the `parent` write are one commit, so one undo step.
    ///
    /// Group order is the flat `lists` order of the group's rows, so the
    /// row lands right before `before`'s row, or right after the group's
    /// last row (after the parent itself when the group is empty, at the
    /// container's end for an empty top level). Only the one row moves:
    /// a parent's children follow it wherever their rows sit.
    ///
    /// Refuses (`Invalid`) a parent that is `inbox`, the list itself, a
    /// missing or archived list or one shown under another, any parent
    /// for a list with children of its own, an archived list, and a
    /// `before` that is not in the destination group. These keep one
    /// device honest; concurrent writes can still reach any state, and
    /// the projection covers it. No-op (no commit, no event) when the
    /// list is already there.
    pub fn place_list(
        &self,
        list_id: &str,
        parent: Option<&str>,
        before: Option<&str>,
    ) -> Result<(), DocError> {
        if is_reserved_list(list_id) {
            return Err(DocError::CannotMoveBuiltin(list_id.into()));
        }
        let (from, map) = self.find_list(list_id)?;
        let pre = self.all_lists();
        let me = pre
            .iter()
            .find(|l| l.id == list_id)
            .ok_or_else(|| DocError::ListNotFound(list_id.into()))?;
        if me.archived_at.is_some() {
            return Err(DocError::Invalid("cannot place an archived list".into()));
        }
        if let Some(p) = parent {
            if p == list_id || is_reserved_list(p) {
                return Err(DocError::Invalid(format!(
                    "{p} cannot be a parent of {list_id}"
                )));
            }
            match pre.iter().find(|l| l.id == p) {
                None => return Err(DocError::ListNotFound(p.into())),
                Some(l) if l.archived_at.is_some() || l.parent.is_some() => {
                    return Err(DocError::Invalid(format!("{p} cannot be a parent")));
                }
                Some(_) => {}
            }
            if pre
                .iter()
                .any(|l| l.archived_at.is_none() && l.parent.as_deref() == Some(list_id))
            {
                return Err(DocError::Invalid(format!("{list_id} has children")));
            }
        }
        // The destination group's rows, the mover left out.
        let group: Vec<&str> = pre
            .iter()
            .filter(|l| l.id != list_id && l.archived_at.is_none() && l.parent.as_deref() == parent)
            .map(|l| l.id.as_str())
            .collect();
        let lists = self.lists();
        let raw_index =
            |id: &str| -> Result<usize, DocError> { self.find_list(id).map(|(i, _)| i) };
        // Insert-before position in the container as it stands.
        let at = match before {
            Some(b) => {
                if !group.contains(&b) {
                    return Err(DocError::Invalid(format!(
                        "{b} is not in the destination group"
                    )));
                }
                raw_index(b)?
            }
            None => match (group.last(), parent) {
                (Some(last), _) => raw_index(last)? + 1,
                (None, Some(p)) => raw_index(p)? + 1,
                (None, None) => lists.len(),
            },
        };
        // `mov` takes the final index, the mover already taken out.
        let to = if from < at { at - 1 } else { at };
        let stored = read_string(&map, KEY_PARENT).filter(|s| !s.is_empty());
        let write_parent = stored.as_deref() != parent;
        if from == to && !write_parent {
            return Ok(());
        }
        if from != to {
            lists.mov(from, to)?;
        }
        if write_parent {
            match parent {
                Some(p) => map.insert(KEY_PARENT, p)?,
                None => {
                    map.delete(KEY_PARENT)?;
                }
            }
        }
        self.inner.commit();
        self.emit_list_diff(&pre);
        Ok(())
    }

    /// Emit the list events between `pre` and the lists as they now
    /// stand (`diff_lists`), for a commit that touched only lists.
    fn emit_list_diff(&self, pre: &[ListView]) {
        let mut emitted = Vec::new();
        diff_lists(pre, &self.all_lists(), &mut emitted);
        for ev in emitted {
            self.push_event(ev);
        }
    }

    /// For an **active** list, `target_index` addresses the active-list
    /// projection (archived rows excluded — the index space clients'
    /// draggable navs actually render); it is resolved to the raw CRDT
    /// index here. Moving an archived list keeps raw-index semantics
    /// (no client UI reorders archived lists).
    pub fn move_list(&self, list_id: &str, target_index: usize) -> Result<(), DocError> {
        if is_reserved_list(list_id) {
            return Err(DocError::CannotMoveBuiltin(list_id.into()));
        }
        let lists = self.lists();
        let (from, map) = self.find_list(list_id)?;
        let len = lists.len();
        let to = if read_i64(&map, KEY_ARCHIVED_AT).is_none() {
            self.resolve_active_move_target(list_id, target_index)?
        } else {
            target_index.min(len.saturating_sub(1))
        };
        if from == to {
            return Ok(());
        }
        lists.mov(from, to)?;
        self.inner.commit();
        let index = self
            .visible_list_index(list_id)
            .ok_or_else(|| DocError::ListNotFound(list_id.to_string()))?;
        self.push_event(AppEvent::ListMoved {
            id: list_id.to_string(),
            index,
        });
        Ok(())
    }

    /// Delete a user list (`spec/inbox-plan.md` "Mutation contracts").
    /// Refuses for the reserved `inbox` and `events`. Every item located
    /// in the list (open, closed and binned) is relocated to Inbox with
    /// a fresh placement and one shared `inbox_at = now`; with
    /// [`DeleteListMode::ToBin`] the open items are binned too (done and
    /// cancelled ones stay closed, unbinned, in Inbox). Workflow registers, stamps and everything else stay. One
    /// commit, so one undo restores the row and every register. The
    /// abandoned order container remains as unreachable history.
    pub fn delete_list(&self, list_id: &str, mode: DeleteListMode) -> Result<(), DocError> {
        if is_reserved_list(list_id) {
            return Err(DocError::CannotDeleteBuiltin(list_id.into()));
        }
        let (idx, _) = self.find_list(list_id)?;
        let located: Vec<String> = {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            guard.resolved(list_id)
        };
        let pre_items: Vec<ItemView> = self.iter_items().collect();
        let pre_lists: Vec<ListView> = self.all_lists();
        let pre_settings = self.get_settings();
        let now = now_millis();
        for item_id in &located {
            let map = self.find_item(item_id)?;
            write_location(&map, LIST_INBOX, "")?;
            map.insert(KEY_INBOX_AT, now)?;
            if mode == DeleteListMode::ToBin && is_open(&map) {
                map.insert(KEY_BINNED_AT, now)?;
            }
        }
        // Its children are promoted in the same commit, visibly, rather
        // than through the projection's fallback
        // (`spec/nested-lists-plan.md` "Writes"). A peer that misses
        // this still lands on the fallback.
        let lists = self.lists();
        for i in 0..lists.len() {
            if let Some(row) = list_map_at(&lists, i)
                && read_string(&row, KEY_PARENT).as_deref() == Some(list_id)
            {
                row.delete(KEY_PARENT)?;
            }
        }
        self.lists().delete(idx, 1)?;
        self.inner.commit();
        // Rare operation; a wholesale rebuild is simpler than patching
        // two lists' shadows plus membership.
        self.rebuild_index();
        // Emit the full pre/post state diff: each item picks up an
        // `ItemListChanged` (now `inbox`), plus `ItemLifecycleChanged`
        // when binned, plus the `ListRemoved` for the gone list.
        self.emit_state_diff(&pre_items, &pre_lists, &pre_settings);
        Ok(())
    }

    /// Explicit, idempotent order-entry repair (never run implicitly by
    /// reads): removes stale and duplicate entries and materializes
    /// real entries for **open** fallback-tail items, in one commit.
    /// Closed tail items are left entry-less: their position only
    /// matters again once they reopen, and the next pass materializes
    /// them then. Also deletes ListMeta rows that repeat an earlier
    /// row's id (see [`Self::all_lists`]). Returns the number of
    /// repairs; `0` means the doc was clean and nothing was committed.
    /// Visible projections are unchanged by construction, so no events
    /// are emitted, and the commit carries [`SWEEP_ORIGIN`] so it never
    /// lands on the undo stack. Never sweeps; see
    /// [`reconcile_with`](Self::reconcile_with).
    pub fn reconcile(&self) -> Result<usize, DocError> {
        self.reconcile_with(None)
    }

    /// [`reconcile`](Self::reconcile) plus the aged sweep. With
    /// `sweep_closed_before = Some(cutoff)` (unix millis) the order
    /// entries of items closed since before `cutoff` — binned by
    /// `binned_at`, else Done / Cancelled by the register's `at` — are
    /// removed as well, so an order container stops growing with the
    /// list's lifetime. Nothing visible changes: a closed item is
    /// outside the open projection and its accounting
    /// (`ProjectionIndex::open_members`), so the list keeps its O(open)
    /// fast paths. The cost is restore position: a swept item that
    /// reopens lands at the fallback tail (`spec/data-model.md`
    /// "Reconciliation"). Deterministic and idempotent for a fixed
    /// `cutoff`; concurrent with a reopen on another device it
    /// converges to that tail placement.
    pub fn reconcile_with(&self, sweep_closed_before: Option<i64>) -> Result<usize, DocError> {
        struct ListPlan {
            stale: Vec<usize>,
            /// (item_id, placement_id) entries to append for
            /// fallback-tail items, in deterministic tail order.
            append: Vec<OrderEntry>,
        }
        // Items located in a list with an empty placement get a fresh
        // one written plus a matching entry. (A missing or unparseable
        // location projects into Inbox, which has no entries to repair.)
        let mut fix_location: Vec<(String, String, String)> = Vec::new();
        let mut plans: HashMap<String, ListPlan> = HashMap::new();
        // Items whose entries the sweep drops, decided off the item maps
        // before the index lock is taken.
        let sweep: HashSet<String> = match sweep_closed_before {
            None => HashSet::new(),
            Some(cutoff) => self
                .iter_items()
                .filter(|i| {
                    let closed_since = match i.binned_at {
                        Some(at) => Some(at),
                        None if i.is_closed() => Some(i.lifecycle_at),
                        None => None,
                    };
                    closed_since.is_some_and(|at| at < cutoff)
                })
                .map(|i| i.id)
                .collect(),
        };
        {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            let mut lists: HashSet<&String> = guard.raw_orders.keys().collect();
            lists.extend(guard.members.keys());
            // Inbox is a queue with no order container to repair
            // (`spec/inbox-plan.md` "`order/inbox`").
            lists.retain(|l| l.as_str() != LIST_INBOX);
            for list_id in lists {
                let mut seen = HashSet::new();
                let mut stale = Vec::new();
                for (i, entry) in guard
                    .raw_orders
                    .get(list_id)
                    .map(Vec::as_slice)
                    .unwrap_or(&[])
                    .iter()
                    .enumerate()
                {
                    let visible = entry.as_ref().is_some_and(|e| {
                        guard.meta.get(&e.item_id).is_some_and(|m| {
                            m.list_id == *list_id && m.placement_id == e.placement_id
                        }) && !sweep.contains(&e.item_id)
                            && seen.insert(e.item_id.clone())
                    });
                    if !visible {
                        stale.push(i);
                    }
                }
                // Open fallback tail in its deterministic order. Closed
                // tail items (swept or lost) stay entry-less.
                let mut tail: Vec<&String> = guard
                    .members
                    .get(list_id)
                    .into_iter()
                    .flatten()
                    .filter(|id| !seen.contains(*id) && guard.meta[*id].listed())
                    .collect();
                tail.sort_by(|a, b| guard.tail_cmp(list_id, a, b));
                let mut append = Vec::new();
                for id in tail {
                    let m = &guard.meta[id];
                    if m.placement_id.is_empty() {
                        let placement = new_id();
                        fix_location.push((id.clone(), list_id.clone(), placement.clone()));
                        append.push(OrderEntry {
                            item_id: id.clone(),
                            placement_id: placement,
                        });
                    } else {
                        append.push(OrderEntry {
                            item_id: id.clone(),
                            placement_id: m.placement_id.clone(),
                        });
                    }
                }
                if !stale.is_empty() || !append.is_empty() {
                    plans.insert(list_id.clone(), ListPlan { stale, append });
                }
            }
        }
        // Focus backstop: prune dead refs (unparseable / missing / closed /
        // binned / duplicate; foreign refs are the host's to judge and are
        // kept) from the focus container. Idempotent; the
        // primary compaction paths are auto-remove-on-Done and the sweep
        // folded into each focus mutation (`spec/focus.md`).
        let focus_dead = self.scan_focus().dead_idx;
        let list_dups = self.duplicate_list_rows();
        if plans.is_empty() && focus_dead.is_empty() && list_dups.is_empty() {
            return Ok(0);
        }
        let mut repairs = 0usize;
        // Later duplicate rows first, in reverse so indices stay valid.
        // The first row per id is the one every mutator reaches, so the
        // visible list is unchanged.
        let lists = self.lists();
        for p in list_dups.iter().rev() {
            lists.delete(*p, 1)?;
            repairs += 1;
        }
        for (item_id, list_id, placement) in &fix_location {
            let map = self.find_item(item_id)?;
            map.insert(
                KEY_LOCATION,
                Location {
                    list_id: list_id.clone(),
                    placement_id: placement.clone(),
                }
                .encode()
                .as_str(),
            )?;
        }
        for (list_id, plan) in &plans {
            let order = self.order_list(list_id);
            for p in plan.stale.iter().rev() {
                order.delete(*p, 1)?;
                repairs += 1;
            }
            for entry in &plan.append {
                order.push(entry.encode().as_str())?;
                repairs += 1;
            }
        }
        let focus = self.focus_list();
        for p in focus_dead.iter().rev() {
            focus.delete(*p, 1)?;
            repairs += 1;
        }
        self.inner
            .commit_with(CommitOptions::new().origin(SWEEP_ORIGIN));
        self.rebuild_index();
        Ok(repairs)
    }

    // ---------- reads ----------

    /// Items of one list in resolved order, all lifecyclees except binned
    /// unless `include_binned`.
    pub fn items_in_list(&self, list_id: &str, include_binned: bool) -> Vec<ItemView> {
        let resolved = {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            guard.resolved(list_id)
        };
        resolved
            .iter()
            .filter_map(|id| self.get_item(id))
            .filter(|i| include_binned || !i.is_binned())
            .collect()
    }

    /// The binned items, in [`all_items`](Self::all_items) order. Only
    /// the items the index has as not open are looked at, and only the
    /// binned ones among them are materialized: a long Done history
    /// costs one register read an item, not a view.
    pub fn binned_items(&self) -> Vec<ItemView> {
        let items = self.items();
        // Which are binned first, in no order; then only those are put
        // in order, so the closed history is never sorted.
        let binned: HashSet<String> = {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            guard
                .meta
                .iter()
                .filter(|(_, m)| !m.open)
                .filter(|(id, _)| {
                    item_map_of(&items, id)
                        .is_some_and(|map| read_i64(&map, KEY_BINNED_AT).is_some())
                })
                .map(|(id, _)| id.clone())
                .collect()
        };
        if binned.is_empty() {
            return Vec::new();
        }
        self.item_ids_where(|id, _| binned.contains(id))
            .iter()
            .filter_map(|id| self.get_item(id))
            .collect()
    }

    /// One list's Open projection as views: what
    /// [`items_in_list`](Self::items_in_list) keeps of
    /// [`ItemView::is_listed`], without materializing the closed and
    /// binned items it would drop.
    pub fn open_items_in_list(&self, list_id: &str) -> Vec<ItemView> {
        self.open_item_ids(list_id)
            .iter()
            .filter_map(|id| self.get_item(id))
            .collect()
    }

    /// Every open item ([`ItemView::is_open`]: not closed, not binned;
    /// Inbox's dated ones included), in [`all_items`](Self::all_items)
    /// order, without materializing the rest.
    pub fn open_items(&self) -> Vec<ItemView> {
        self.item_ids_where(|_, m| m.open)
            .iter()
            .filter_map(|id| self.get_item(id))
            .collect()
    }

    /// How many items each list's Open projection holds
    /// ([`ItemView::is_listed`]), by list id, read off the index. A
    /// list with none has no entry.
    pub fn open_counts(&self) -> HashMap<String, usize> {
        let guard = self.item_index.lock().expect("item index mutex poisoned");
        guard
            .open_by_list
            .iter()
            .map(|(list, ids)| (list.clone(), ids.len()))
            .collect()
    }

    /// Inbox's queue rows (`crate::inbox::doc_rows`): its Open
    /// projection, and the closed undated items `keep` names, in
    /// resolved order. Binned items may be among them; the caller drops
    /// those.
    pub(crate) fn inbox_rows(&self, keep: impl Fn(&str) -> bool) -> Vec<ItemView> {
        let ids = {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            guard.resolved_where(LIST_INBOX, |id, m| {
                m.listed() || (!m.open && !m.dated && keep(id))
            })
        };
        ids.iter().filter_map(|id| self.get_item(id)).collect()
    }

    /// The ids of the items whose meta `keep` passes, in
    /// [`all_items`](Self::all_items) order.
    fn item_ids_where(&self, keep: impl Fn(&str, &ItemMeta) -> bool) -> Vec<String> {
        let lists = self.ordered_list_ids();
        let guard = self.item_index.lock().expect("item index mutex poisoned");
        lists
            .iter()
            .flat_map(|list_id| guard.resolved_where(list_id, &keep))
            .collect()
    }

    /// Every ListMeta row in CRDT order — the canonical projection.
    /// Includes archived lists; archiving never removes a list from
    /// here (`spec/data-model.md` "Archived lists"). Use
    /// [`Self::active_lists`] for the active-workspace view.
    ///
    /// **One row per id.** Two ListMeta rows can share an id — two
    /// peers importing the same JSON file while both offline each push
    /// a row for the same preserved id, or a direct Loro writer does it
    /// on purpose. The first row in container order is the list (the
    /// same row every id-keyed mutator reaches through `find_list`);
    /// later rows are invisible garbage that `reconcile` removes.
    ///
    /// Each row's `parent` is resolved here over every row
    /// ([`resolve_list_parents`]).
    pub fn all_lists(&self) -> Vec<ListView> {
        let lists = self.lists();
        let mut out = Vec::with_capacity(lists.len());
        let mut raw: Vec<Option<String>> = Vec::with_capacity(lists.len());
        let mut seen: HashSet<String> = HashSet::with_capacity(lists.len());
        for i in 0..lists.len() {
            if let Some(map) = list_map_at(&lists, i)
                && let Some(view) = list_view(&map)
                && seen.insert(view.id.clone())
            {
                raw.push(read_string(&map, KEY_PARENT).filter(|s| !s.is_empty()));
                out.push(view);
            }
        }
        let rows: Vec<(&str, Option<&str>, bool)> = out
            .iter()
            .zip(&raw)
            .map(|(l, p)| (l.id.as_str(), p.as_deref(), l.archived_at.is_some()))
            .collect();
        let parents = resolve_list_parents(&rows);
        for (l, p) in out.iter_mut().zip(parents) {
            l.parent = p;
        }
        out
    }

    /// Raw indices of ListMeta rows that repeat an earlier row's id, in
    /// ascending order — the rows [`Self::all_lists`] hides.
    fn duplicate_list_rows(&self) -> Vec<usize> {
        let lists = self.lists();
        let mut seen: HashSet<String> = HashSet::new();
        let mut dups = Vec::new();
        for i in 0..lists.len() {
            if let Some(map) = list_map_at(&lists, i)
                && let Some(id) = read_string(&map, KEY_ID)
                && !seen.insert(id)
            {
                dups.push(i);
            }
        }
        dups
    }

    /// [`Self::all_lists`] filtered to active (non-archived) lists, in
    /// the same CRDT order.
    pub fn active_lists(&self) -> Vec<ListView> {
        self.all_lists()
            .into_iter()
            .filter(|l| l.archived_at.is_none())
            .collect()
    }

    pub fn get_settings(&self) -> SettingsView {
        settings_view(&self.settings_map())
    }

    /// Semantic full-account export. This is intentionally a compact,
    /// human-readable data dump rather than a CRDT/state backup. Items
    /// are emitted grouped per list in resolved order, so array order
    /// carries the ordering across the export/import boundary.
    pub fn export_json(&self) -> JsonExport {
        let s = self.get_settings();
        let mut lists = Vec::with_capacity(self.lists().len() + 1);
        lists.push(ExportList {
            id: LIST_INBOX.to_string(),
            name: INBOX_NAME.to_string(),
            icon: None,
            // Inbox's default view rides on `settings.inbox_view`, not
            // on its (nonexistent) ListMeta row.
            view: None,
            archived_at: None,
            created_at: None,
            builtin: true,
            parent: None,
        });
        lists.extend(self.all_lists().into_iter().map(|list| ExportList {
            id: list.id,
            name: list.name,
            icon: list.icon,
            view: list.default_view.map(|v| v.encode()),
            archived_at: list.archived_at,
            created_at: Some(list.created_at),
            builtin: false,
            parent: list.parent,
        }));

        let items = self.iter_items().map(export_item).collect();

        JsonExport {
            version: 1,
            settings: ExportSettings {
                inbox_view: s.inbox_view.map(|v| v.encode()),
            },
            lists,
            items,
            // Visible refs only, in Focus order — dead garbage (foreign,
            // missing, non-open, duplicate) never rides an export.
            focus: self.scan_focus().visible_item_ids(),
        }
    }

    /// Pretty-printed JSON dump of `export_json` — what the web client
    /// hands the user as `monoplan-*.json`. Pretty by default because the
    /// file is meant to be opened in a text editor; consumers wanting a
    /// compact form can re-serialize. Serialization of `JsonExport` is
    /// statically infallible (only strings, ints, bools, vecs, options),
    /// so the `expect` is a structural invariant, not user-reachable.
    pub fn export_json_string(&self) -> String {
        serde_json::to_string_pretty(&self.export_json())
            .expect("JsonExport contains only primitives — serialization is infallible")
    }

    /// Additive, **idempotent** JSON import (`spec/data-model.md` "JSON
    /// export / import"). Lists and items keep their exported ids when
    /// those are well-formed, and a row whose id is already in the doc
    /// is **skipped untouched** (counted in `lists_existing` /
    /// `items_existing`): no text, placement, lifecycle or notes update,
    /// so importing the same file twice is a no-op and a backup can be
    /// merged back without duplicating what's still here. A missing,
    /// blank or malformed id is minted fresh (and so always imports).
    /// Items follow the id-map: anything in the source's `inbox` lands in
    /// the local `inbox` (and `events` in the local `events`), builtin
    /// entries are not duplicated, and items whose `list_id` references
    /// a list not present in the export fall back to `inbox` (same orphan
    /// handling as `delete_list`). Fresh items get fresh placements.
    /// Focus membership (`spec/focus.md`) rides `export.focus`: refs to
    /// items *added by this import* are **appended** after any existing
    /// local Focus (additive import doesn't disturb local curation,
    /// and an item already here keeps whatever Focus state it has);
    /// refs to skipped or non-Open items are dropped silently, like
    /// malformed `when` values. All writes land in a single Loro
    /// commit; UI events are emitted via the standard pre/post
    /// state-diff.
    ///
    /// Into the personal workspace ([`Doc::set_personal`]) the items
    /// land with no assignee: nothing there shows one or can clear it.
    pub fn import_json(&self, export: &JsonExport) -> Result<ImportSummary, DocError> {
        if export.version != 1 {
            return Err(DocError::Invalid(format!(
                "unsupported export version: {} (expected 1)",
                export.version
            )));
        }

        let pre_items: Vec<ItemView> = self.iter_items().collect();
        let pre_lists: Vec<ListView> = self.all_lists();
        let pre_settings = self.get_settings();

        let mut id_map: HashMap<String, String> = HashMap::new();
        id_map.insert(LIST_INBOX.to_string(), LIST_INBOX.to_string());

        let lists = self.lists();
        let mut lists_added: usize = 0;
        let mut lists_existing: usize = 0;
        // Rows this import added that name a parent: written once every
        // row is in, since a parent can come after its child in the file.
        let mut parents_to_write: Vec<(LoroMap, String)> = Vec::new();
        for src_list in &export.lists {
            // The reserved id is seeded above; any other row flagged
            // builtin collapses into the local `inbox`.
            if src_list.builtin || src_list.id == LIST_INBOX {
                if !src_list.id.is_empty() {
                    id_map.insert(src_list.id.clone(), LIST_INBOX.to_string());
                }
                continue;
            }
            let name = src_list.name.trim();
            if name.is_empty() {
                continue;
            }
            // Skip on match: a well-formed id already in the doc (active
            // or archived, and including a row earlier in this same file)
            // is the same list. It is left exactly as it is — not renamed,
            // not un-archived — and its items route to it.
            let keep_id = is_well_formed_id(&src_list.id);
            if keep_id && self.find_list(&src_list.id).is_ok() {
                id_map.insert(src_list.id.clone(), src_list.id.clone());
                lists_existing += 1;
                continue;
            }
            let new_list_id = if keep_id {
                src_list.id.clone()
            } else {
                new_id()
            };
            let map = lists.push_container(LoroMap::new())?;
            let created_at = src_list.created_at.unwrap_or_else(now_millis);
            map.insert(KEY_ID, new_list_id.as_str())?;
            map.insert(KEY_NAME, name)?;
            map.insert(KEY_CREATED_AT, created_at)?;
            // Carry the display icon through; a trimmed-empty value (or none)
            // leaves the key unset so clients fall back to the built-in glyph.
            if let Some(icon) = src_list
                .icon
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                map.insert(KEY_ICON, icon)?;
            }
            // Carry the saved default view through. An unrecognized value
            // in a hand-edited export is dropped rather than stored, so
            // the doc never holds a view string this build can't read.
            if let Some(view) = src_list.view.as_deref().and_then(DefaultView::parse) {
                map.insert(KEY_VIEW, view.encode())?;
            }
            // Archive state round-trips; exports written before the field
            // existed carry no `archivedAt` and import as active.
            if let Some(t) = src_list.archived_at {
                map.insert(KEY_ARCHIVED_AT, t)?;
            }
            if let Some(p) = src_list.parent.as_deref().filter(|p| !p.is_empty()) {
                parents_to_write.push((map.clone(), p.to_string()));
            }
            // A blank source id can't be referenced by items, so it never
            // enters the map (two blank-id lists must not alias).
            if !src_list.id.is_empty() {
                id_map.insert(src_list.id.clone(), new_list_id);
            }
            lists_added += 1;
        }
        // Mapped like an item's `listId`; one naming Inbox or a list the
        // file doesn't hold stays top level. Anything else odd the
        // projection reads as top level.
        for (map, src_parent) in parents_to_write {
            if let Some(p) = id_map.get(&src_parent).filter(|p| p.as_str() != LIST_INBOX) {
                map.insert(KEY_PARENT, p.as_str())?;
            }
        }

        let mut items_added: usize = 0;
        let items_skipped: usize = 0;
        let mut items_existing: usize = 0;
        // Source item id → (local id, was-Open) — feeds the focus remap
        // below. Only items *added here* enter it, so refs to
        // already-present items drop out.
        let mut item_id_map: HashMap<String, (String, bool)> = HashMap::new();
        for src_item in &export.items {
            // Empty is an untitled item, imported like any other.
            let text = src_item.text.trim();
            // Skip on match: the item is already here (live, done or
            // binned — only a hard delete removes the key). Nothing about
            // it is touched, not even its list.
            let keep_id = is_well_formed_id(&src_item.id);
            if keep_id && self.find_item(&src_item.id).is_ok() {
                items_existing += 1;
                continue;
            }
            let target_list_id = id_map
                .get(&src_item.list_id)
                .cloned()
                .unwrap_or_else(|| LIST_INBOX.to_string());
            let new_item_id = if keep_id {
                src_item.id.clone()
            } else {
                new_id()
            };
            let placement = new_placement(&target_list_id);
            // The import is the creation: the importer's own id (or none,
            // with no author) replaces the file's `created_by`. The
            // assignee is carried as written, except into the personal
            // workspace (`set_personal`).
            let src_item = &ExportItem {
                created_by: self.author.clone(),
                assignee: src_item.assignee.clone().filter(|_| !self.personal),
                ..src_item.clone()
            };
            let state = self.write_item_from_export(
                &new_item_id,
                src_item,
                text,
                src_item.notes.trim(),
                &Location {
                    list_id: target_list_id.clone(),
                    placement_id: placement.clone(),
                },
                src_item.binned_at,
            )?;
            // Inbox is a queue: no entry (`spec/inbox-plan.md`).
            if target_list_id != LIST_INBOX {
                self.order_list(&target_list_id).push(
                    OrderEntry {
                        item_id: new_item_id.clone(),
                        placement_id: placement,
                    }
                    .encode()
                    .as_str(),
                )?;
            }
            let open = src_item.binned_at.is_none() && state.is_open();
            if !src_item.id.is_empty() {
                item_id_map.insert(src_item.id.clone(), (new_item_id, open));
            }
            items_added += 1;
        }

        // Re-establish Focus membership for the items added above,
        // appended after any existing local refs. Ids are preserved, so
        // a ref can in principle name an item local Focus already holds
        // (a hand-edited file, or a fresh id that was also added in a
        // previous import of a sibling file) — seed the dedup set with
        // the local refs so the container never gains a duplicate.
        // Foreign-doc refs (never emitted, but a hand-edited file could
        // carry one) and refs to skipped / non-Open items drop out.
        let mut focus_added: usize = 0;
        let focus = self.focus_list();
        let mut focus_seen: HashSet<String> = self
            .focus_raw()
            .iter()
            .filter_map(|s| FocusRef::parse(s))
            .filter(FocusRef::is_local)
            .map(|r| r.item_id)
            .collect();
        for raw in &export.focus {
            let Some(r) = FocusRef::parse(raw).filter(FocusRef::is_local) else {
                continue;
            };
            let Some((new_item_id, true)) = item_id_map.get(&r.item_id) else {
                continue;
            };
            if !focus_seen.insert(new_item_id.clone()) {
                continue;
            }
            focus.push(FocusRef::local(new_item_id).encode().as_str())?;
            focus_added += 1;
        }

        self.inner.commit();
        self.rebuild_index();
        self.emit_state_diff(&pre_items, &pre_lists, &pre_settings);
        // Focus isn't covered by the state diff; mirror the mutators'
        // manual signal so the lens re-renders after an import.
        if focus_added > 0 {
            self.push_event(AppEvent::FocusChanged);
        }

        Ok(ImportSummary {
            lists_added,
            items_added,
            items_skipped,
            focus_added,
            lists_existing,
            items_existing,
        })
    }

    /// Write one item map under `id` from its export form: every field
    /// an [`ExportItem`] carries, with the caller's `text`, `notes`,
    /// `location` and bin mask. A malformed when / duration /
    /// place is dropped, not rejected. Shared by [`import_json`]
    /// (Self::import_json) and [`adopt_items`](Self::adopt_items); the
    /// caller writes the order entry and commits. Returns the workflow
    /// state written.
    fn write_item_from_export(
        &self,
        id: &str,
        src: &ExportItem,
        text: &str,
        notes: &str,
        location: &Location,
        binned_at: Option<i64>,
    ) -> Result<WorkflowState, DocError> {
        let map = self.items().insert_container(id, LoroMap::new())?;
        map.insert(KEY_ID, id)?;
        map.insert(KEY_TEXT, text)?;
        write_location(&map, &location.list_id, &location.placement_id)?;
        map.insert(KEY_CREATED_AT, src.created_at)?;
        // Attribution as the caller resolved it: `import_json` stamps the
        // importer, `adopt_items` carries the creator across a move.
        if let Some(author) = src
            .created_by
            .as_deref()
            .map(str::trim)
            .filter(|a| !a.is_empty())
        {
            map.insert(KEY_CREATED_BY, author)?;
        }
        if let Some(assignee) = src
            .assignee
            .as_deref()
            .map(str::trim)
            .filter(|a| !a.is_empty() && a.len() <= MAX_ASSIGNEE_LEN)
        {
            map.insert(KEY_ASSIGNEE, assignee)?;
        }
        // Workflow register + reflection stamps. An unrecognized
        // state name in a hand-edited export degrades to Backlog:
        // visible and open.
        let state =
            WorkflowState::parse_name(&src.lifecycle.state).unwrap_or(WorkflowState::Backlog);
        let at = src.lifecycle.at;
        // The exact fallback value stays unwritten so a plain
        // Backlog item round-trips to a keyless map.
        if state != WorkflowState::Backlog || at != src.created_at {
            let from_state = src
                .lifecycle
                .from_state
                .as_deref()
                .and_then(WorkflowState::parse_name);
            write_workflow(&map, state, at, from_state)?;
        }
        if let Some(t) = src.started_at {
            map.insert(KEY_STARTED_AT, t)?;
        }
        if let Some(value) = src.when.as_deref().and_then(|w| parse_when(w).ok()) {
            map.insert(KEY_WHEN, value.as_str())?;
        }
        if let Some(value) = src
            .when_suggested
            .as_deref()
            .and_then(|w| parse_floating_when(w).ok())
        {
            map.insert(KEY_WHEN_SUGGESTED, value.as_str())?;
        }
        if src.event {
            map.insert(KEY_EVENT, true)?;
        }
        // Same leniency for an out-of-range duration.
        if let Some(n) = src
            .duration
            .filter(|n| (1..=MAX_DURATION_MINUTES).contains(n))
        {
            map.insert(KEY_DURATION, i64::from(n))?;
        }
        // And for a malformed place: dropped rather than rejected.
        if let Some(place) = src.place.as_ref().and_then(|p| p.normalized().ok()) {
            map.insert(KEY_PLACE, place.to_loro_value())?;
        }
        if !notes.is_empty() {
            let text = map.ensure_mergeable_text(KEY_NOTES)?;
            text.insert(0, notes)?;
        }
        // Malformed subtasks (empty or overlong text, a repeated id) are
        // dropped rather than rejected; a blank id is minted.
        if !src.subtasks.is_empty() {
            let list = map.ensure_mergeable_movable_list(KEY_SUBTASKS)?;
            let mut seen = HashSet::new();
            for sub in src.subtasks.iter().take(MAX_SUBTASKS) {
                let Ok(text) = normalize_subtask_text(&sub.text) else {
                    continue;
                };
                let id = if sub.id.trim().is_empty() {
                    new_id()
                } else {
                    sub.id.trim().to_string()
                };
                if !seen.insert(id.clone()) {
                    continue;
                }
                let node = Subtask {
                    id,
                    text,
                    done: sub.done,
                };
                list.insert(list.len(), node.to_loro_value())?;
            }
        }
        if let Some(t) = src.done_at {
            map.insert(KEY_DONE_AT, t)?;
        }
        if let Some(t) = binned_at {
            map.insert(KEY_BINNED_AT, t)?;
        }
        if location.list_id == LIST_INBOX
            && let Some(t) = src.inbox_at
        {
            map.insert(KEY_INBOX_AT, t)?;
        }
        Ok(state)
    }

    /// Write the `files` entries of an adopted item, uncommitted. An
    /// entry needs its key and well-formed fields, and an id this doc
    /// does not hold live; anything else is dropped, not rejected.
    fn adopt_files(&self, src: &ExportItem) -> Result<(), DocError> {
        let files = self.files_map();
        for f in &src.files {
            let Some(key) = f.key.as_deref().and_then(parse_file_key) else {
                continue;
            };
            let (Ok(name), Ok(mime)) = (normalize_file_name(&f.name), normalize_file_mime(&f.mime))
            else {
                continue;
            };
            if !is_well_formed_id(&f.id) || i64::try_from(f.size).is_err() {
                continue;
            }
            // An entry marked for purge is one this doc let go of (the
            // item is moving back): the arrival replaces it.
            if files.get(&f.id).is_some()
                && self.file_entry(&f.id).is_none_or(|e| e.to_purge.is_none())
            {
                continue;
            }
            let entry = FileEntry {
                item: src.id.clone(),
                file: ItemFile {
                    id: f.id.clone(),
                    name,
                    mime,
                    size: f.size,
                    created_at: f.created_at.unwrap_or_else(now_millis),
                    created_by: f.created_by.clone().filter(|a| !a.trim().is_empty()),
                },
                key,
                to_purge: None,
                destroy: false,
            };
            files.insert(&f.id, entry.to_loro_value())?;
        }
        Ok(())
    }

    // ---------- cross-doc move (`spec/sharing-plan.md` "Cross-doc move") ----------

    /// The export form of `item_ids`, in the given order: what
    /// [`adopt_items`](Self::adopt_items) on another doc takes. Unlike
    /// `export_json`, each attachment carries its key. Read only.
    /// Errors on an unknown or repeated id.
    pub fn export_items(&self, item_ids: &[&str]) -> Result<Vec<ExportItem>, DocError> {
        assert_unique_item_ids(item_ids)?;
        item_ids
            .iter()
            .map(|id| {
                let mut item = self
                    .get_item(id)
                    .map(export_item)
                    .ok_or_else(|| DocError::ItemNotFound((*id).to_string()))?;
                // The whole entry travels, key included: the target doc
                // gets a server-side copy of the blob under the same id.
                for file in &mut item.files {
                    if let Some(entry) = self.live_file_entry(&file.id) {
                        file.key = Some(hex::encode(entry.key));
                        file.created_at = Some(entry.file.created_at);
                        file.created_by = entry.file.created_by;
                    }
                }
                Ok(item)
            })
            .collect()
    }

    /// The receiving half of a cross-doc move: insert `items` (another
    /// doc's [`export_items`](Self::export_items)) as a block at
    /// `target_index` of `list_id`'s Open projection, in one commit.
    ///
    /// Ids are **preserved**, so item URLs and Focus refs keep
    /// resolving; an id this doc already holds (live, done or binned)
    /// rejects the whole call, as does a malformed or repeated one.
    /// Every field travels (text, notes as plain content, when, duration, place, workflow state and stamps, creator), with
    /// three exceptions: the item is located in `list_id`, it lands
    /// **not binned** (a move out of the Bin restores), and the
    /// assignee travels only when it is this doc's author. The mover is
    /// the one account known to be a member here; anyone else may not
    /// be, so their assignment is dropped rather than left dangling.
    ///
    /// Attachments travel as entries under their own ids and keys
    /// (`spec/attachments.md` "Cross-doc move"). The host copies each
    /// blob to this doc on the server **before** calling, so the entries
    /// never name bytes that are not there. An attachment with no key
    /// (a JSON export) or a malformed one is dropped.
    pub fn adopt_items(
        &self,
        items: &[ExportItem],
        list_id: &str,
        target_index: usize,
    ) -> Result<(), DocError> {
        self.assert_list_exists(list_id)?;
        if items.is_empty() {
            return Ok(());
        }
        let ids: Vec<&str> = items.iter().map(|i| i.id.as_str()).collect();
        assert_unique_item_ids(&ids)?;
        for id in &ids {
            if !is_well_formed_id(id) {
                return Err(DocError::Invalid(format!("malformed item id: {id}")));
            }
            if self.find_item(id).is_ok() {
                return Err(DocError::Invalid(format!("item already in this doc: {id}")));
            }
        }
        let pre_items: Vec<ItemView> = self.iter_items().collect();
        let pre_lists: Vec<ListView> = self.all_lists();
        let pre_settings = self.get_settings();
        let raw_pos = self.plan_target(list_id, target_index, true, None).raw_pos;
        let order = self.order_list(list_id);
        // Into Inbox: a deliberate arrival, so one shared `inbox_at`
        // and no entries (`spec/inbox-plan.md`).
        let queued = list_id == LIST_INBOX;
        let now = now_millis();
        for (i, src) in items.iter().enumerate() {
            let placement = new_placement(list_id);
            let arrived = ExportItem {
                inbox_at: queued.then_some(now),
                assignee: src
                    .assignee
                    .clone()
                    .filter(|a| self.author.as_deref() == Some(a.as_str())),
                ..src.clone()
            };
            self.write_item_from_export(
                &src.id,
                &arrived,
                &src.text,
                &src.notes,
                &Location {
                    list_id: list_id.to_string(),
                    placement_id: placement.clone(),
                },
                None,
            )?;
            self.adopt_files(src)?;
            if queued {
                continue;
            }
            let entry = OrderEntry {
                item_id: src.id.clone(),
                placement_id: placement,
            }
            .encode();
            let at = raw_pos + i;
            if at >= order.len() {
                order.push(entry.as_str())?;
            } else {
                order.insert(at, entry.as_str())?;
            }
        }
        self.inner.commit();
        self.rebuild_index();
        self.emit_state_diff(&pre_items, &pre_lists, &pre_settings);
        Ok(())
    }

    /// The giving half of a cross-doc move: remove `item_ids` and their
    /// order entries and mark their attachments for purge in one
    /// commit, whatever their lifecycle. Unlike
    /// the Bin's hard delete this is an ordinary undo step (undo puts
    /// the items back), because the items live on in the doc that
    /// adopted them; the host undoes both halves together. Errors on an
    /// unknown or repeated id.
    pub fn release_items(&self, item_ids: &[&str]) -> Result<(), DocError> {
        if item_ids.is_empty() {
            return Ok(());
        }
        assert_unique_item_ids(item_ids)?;
        for item_id in item_ids {
            self.find_item(item_id)?;
        }
        self.remove_items(item_ids, false)
    }

    /// Point the Focus entries of `item_ids` at `doc_id` (`None` ≡ this
    /// doc), each in place, in one commit: what a cross-doc move does to
    /// a starred item so its slot in the lens survives. Ids without an
    /// entry, or already in that form, are skipped. Folds a dead-ref
    /// sweep in, so call it while a local ref still resolves (before
    /// releasing the item, after adopting it). Returns the number of
    /// entries rewritten.
    pub fn retarget_focus(
        &self,
        item_ids: &[&str],
        doc_id: Option<&str>,
    ) -> Result<usize, DocError> {
        if let Some(d) = doc_id
            && (d.is_empty() || d.contains(':'))
        {
            return Err(DocError::Invalid(format!("focus doc id `{d}`")));
        }
        let scan = self.scan_focus();
        let targets: HashSet<&str> = item_ids.iter().copied().collect();
        let hits: Vec<usize> = scan
            .entries
            .iter()
            .enumerate()
            .filter(|(_, r)| targets.contains(r.item_id.as_str()) && r.doc_id.as_deref() != doc_id)
            .map(|(i, _)| i)
            .collect();
        if hits.is_empty() {
            return Ok(0);
        }
        let focus = self.focus_list();
        for &i in scan.dead_idx.iter().rev() {
            focus.delete(i, 1)?;
        }
        // After the sweep, positions align with `entries`.
        for &i in &hits {
            let next = FocusRef {
                doc_id: doc_id.map(str::to_string),
                item_id: scan.entries[i].item_id.clone(),
            };
            focus.set(i, next.encode().as_str())?;
        }
        self.inner.commit();
        self.push_event(AppEvent::FocusChanged);
        Ok(hits.len())
    }

    /// Drop this session's undo / redo history, as a hard delete does.
    /// For a host that links undo steps across docs (a cross-doc move)
    /// and finds one half's history gone: the other half must not be
    /// undone alone.
    pub fn forget_undo(&self) {
        self.rearm_undo();
    }

    /// JSON-string convenience wrapper around `import_json` — what the
    /// web client hands the user-selected file contents to.
    pub fn import_json_str(&self, json: &str) -> Result<ImportSummary, DocError> {
        let export: JsonExport = serde_json::from_str(json)
            .map_err(|e| DocError::Invalid(format!("invalid JSON export: {e}")))?;
        self.import_json(&export)
    }

    pub fn get_item(&self, item_id: &str) -> Option<ItemView> {
        let map = self.find_item(item_id).ok()?;
        self.resolved_view(&map)
    }

    /// [`item_view`] with an orphan's `list_id` resolved to `inbox`
    /// (`spec/inbox-plan.md` "Membership"), so every view agrees with
    /// the projection the item sits in, and with its attachments (they
    /// live outside the item map).
    fn resolved_view(&self, map: &LoroMap) -> Option<ItemView> {
        let mut view = item_view(map)?;
        if !is_reserved_list(&view.list_id) {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            if !guard.live_lists.contains(&view.list_id) {
                view.list_id = LIST_INBOX.to_string();
            }
        }
        view.files = self.files_of(&view.id);
        Some(view)
    }

    pub fn get_list_meta(&self, list_id: &str) -> Option<ListView> {
        // Through `all_lists`: the resolved parent needs every row.
        self.all_lists().into_iter().find(|l| l.id == list_id)
    }

    // ---------- search ----------

    /// Ranked search over items and lists (`spec/search.md`): AND across
    /// query tokens, last token as prefix, at most `limit` hits. Brings
    /// the index up to date with the doc first, so a hit always reflects
    /// current state regardless of which events have been drained.
    pub fn search(&self, input: &str, limit: usize) -> Vec<SearchResult> {
        let mut idx = self.search.lock().expect("search index mutex poisoned");
        if let Some(dirty) = idx.take_dirty() {
            if dirty.all {
                let lists = self.all_lists();
                let items: Vec<ItemView> = self.iter_items().collect();
                idx.rebuild(&lists, &items);
            } else {
                for list_id in &dirty.lists {
                    match self.get_list_meta(list_id) {
                        Some(list) => idx.index_list(&list),
                        None => idx.remove_list(list_id),
                    }
                    // Context tokens follow the list name, so every item
                    // under it is re-read.
                    for item_id in idx.item_ids_in_list(list_id) {
                        self.reconcile_search_item(&mut idx, &item_id);
                    }
                }
                for item_id in &dirty.items {
                    self.reconcile_search_item(&mut idx, item_id);
                }
            }
        }
        idx.query(input, limit)
    }

    fn reconcile_search_item(&self, idx: &mut SearchIndex, item_id: &str) {
        match self.get_item(item_id) {
            Some(item) => idx.index_item(&item),
            None => idx.remove(item_id),
        }
    }

    // ---------- places ----------

    /// This doc's raw place uses (`spec/place-plan.md` "Reuse"), to be
    /// merged with the other open docs' by `merge_place_uses`. Known
    /// places are account-scoped, so there is no per-doc suggestion
    /// query: native hosts call `places::place_suggestions` over their
    /// docs. A scan, not an index: distinct places are few.
    pub fn place_uses(&self) -> Vec<PlaceSuggestion> {
        let items: Vec<ItemView> = self.iter_items().collect();
        place_uses(&items)
    }

    /// Per-list nav view: ids of items in this list that are neither
    /// done nor binned, in resolved order.
    pub fn open_item_ids(&self, list_id: &str) -> Vec<String> {
        let guard = self.item_index.lock().expect("item index mutex poisoned");
        guard.open_by_list.get(list_id).cloned().unwrap_or_default()
    }

    /// Cross-list "Done" view: ids of closed (Done or Cancelled) but
    /// not-binned items, sorted by the workflow register's `at`
    /// descending. Ties broken by id ascending so the order is
    /// deterministic across devices despite client-clock skew. Binned
    /// items are excluded — Bin owns them in the UI even if their
    /// preserved state is closed.
    pub fn done_item_ids(&self) -> Vec<String> {
        let mut items: Vec<ItemView> = self
            .iter_items()
            .filter(|i| i.is_closed() && !i.is_binned())
            .collect();
        items.sort_by(|a, b| {
            b.lifecycle_at
                .cmp(&a.lifecycle_at)
                .then_with(|| a.id.cmp(&b.id))
        });
        items.into_iter().map(|i| i.id).collect()
    }

    /// Cross-list "Bin" view: ids sorted by `binned_at` descending.
    /// Includes items that are also done — done-ness is preserved when
    /// binning. Same tiebreaker as `done_item_ids`.
    pub fn binned_item_ids(&self) -> Vec<String> {
        let mut items: Vec<ItemView> = self.iter_items().filter(|i| i.is_binned()).collect();
        items.sort_by(|a, b| {
            let at = a.binned_at.unwrap_or(0);
            let bt = b.binned_at.unwrap_or(0);
            bt.cmp(&at).then_with(|| a.id.cmp(&b.id))
        });
        items.into_iter().map(|i| i.id).collect()
    }

    /// Materialize every item in canonical walk order: `inbox` first,
    /// then user lists in `lists` container order, then any orphan list
    /// ids (sorted) — each list in its resolved order. This grouped
    /// order is the deterministic replacement for the v1 global CRDT
    /// order; per-list consumers reconstruct their arrays from it.
    /// Intended for one-shot client attachment/resync snapshots; open
    /// mutation paths should use `AppEvent`s instead.
    pub fn all_items(&self) -> Vec<ItemView> {
        self.iter_items().collect()
    }

    /// Canonical list-id walk order backing `iter_items` — see
    /// [`Doc::all_items`].
    fn ordered_list_ids(&self) -> Vec<String> {
        let mut out = vec![LIST_INBOX.to_string()];
        let mut known: HashSet<String> = out.iter().cloned().collect();
        for list in self.all_lists() {
            if known.insert(list.id.clone()) {
                out.push(list.id);
            }
        }
        let mut orphans: Vec<String> = {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            guard
                .members
                .keys()
                .filter(|l| !known.contains(*l))
                .cloned()
                .collect()
        };
        orphans.sort();
        out.extend(orphans);
        out
    }

    fn iter_items(&self) -> impl Iterator<Item = ItemView> + '_ {
        let mut ids: Vec<String> = Vec::new();
        for list_id in self.ordered_list_ids() {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            ids.extend(guard.resolved(&list_id));
        }
        ids.into_iter().filter_map(move |id| self.get_item(&id))
    }

    // ---------- update stream ----------

    /// Encrypted full-state snapshot at the doc's current frontier.
    /// Used by the replica to satisfy a server `SnapshotRequest`.
    /// Independent of `last_persisted_vv` — the snapshot covers the whole
    /// doc, not a delta — so this does not advance any push-state
    /// bookkeeping; producing a snapshot is side-effect-free locally.
    pub fn snapshot_blob(&self, dek: &Dek) -> Result<EncryptedBlob, DocError> {
        let plaintext = self.export_snapshot_bytes()?;
        let (ciphertext, nonce) = dek.seal(&plaintext)?;
        Ok(EncryptedBlob {
            nonce: nonce.to_vec(),
            ciphertext,
        })
    }

    /// Plaintext full-state Loro snapshot. Same bytes that
    /// `snapshot_blob` seals for the server, but unencrypted — for
    /// user-driven backup / interop. Loro's import on a fresh doc
    /// reconstructs identical state from this blob.
    pub fn export_snapshot_bytes(&self) -> Result<Vec<u8>, DocError> {
        Ok(self.inner.export(ExportMode::Snapshot)?)
    }

    /// Encrypted blob containing every commit since `last_persisted_vv`
    /// — the delta the WAL capture path appends. Returns `None` if
    /// there's nothing new to capture.
    pub fn pending_export(&self, dek: &Dek) -> Result<Option<EncryptedBlob>, DocError> {
        if !self.has_uncaptured_ops() {
            return Ok(None);
        }
        let plaintext = self
            .inner
            .export(ExportMode::updates(&self.last_persisted_vv))?;
        let (ciphertext, nonce) = dek.seal(&plaintext)?;
        Ok(Some(EncryptedBlob {
            nonce: nonce.to_vec(),
            ciphertext,
        }))
    }

    /// Encrypted blob containing every commit strictly after `from` —
    /// the outbound-sync export. The replica passes its `server_known_vv`
    /// here so the delta is derived from Loro history, independent of
    /// which WAL rows still exist. Returns `None` when `from` already
    /// covers the whole oplog.
    pub fn export_updates_since(
        &self,
        dek: &Dek,
        from: &VersionVector,
    ) -> Result<Option<EncryptedBlob>, DocError> {
        if from.includes_vv(&self.inner.oplog_vv()) {
            return Ok(None);
        }
        let plaintext = self.inner.export(ExportMode::updates(from))?;
        if plaintext.is_empty() {
            return Ok(None);
        }
        let (ciphertext, nonce) = dek.seal(&plaintext)?;
        Ok(Some(EncryptedBlob {
            nonce: nonce.to_vec(),
            ciphertext,
        }))
    }

    /// Encrypted full-history snapshot at the state described by `vv`,
    /// excluding everything past it. Backs server-snapshot production:
    /// the producer must snapshot exactly the server-known frontier
    /// (`server_known_vv`), never its own unsent local operations, or a
    /// bootstrapping device would receive ops the server update stream
    /// doesn't contain. Implemented as a `fork_at` of the frontiers
    /// corresponding to `vv`.
    pub fn snapshot_blob_at(
        &self,
        dek: &Dek,
        vv: &VersionVector,
    ) -> Result<EncryptedBlob, DocError> {
        let frontiers = self.inner.vv_to_frontiers(vv);
        let fork = self.inner.fork_at(&frontiers)?;
        let plaintext = fork.export(ExportMode::Snapshot)?;
        let (ciphertext, nonce) = dek.seal(&plaintext)?;
        Ok(EncryptedBlob {
            nonce: nonce.to_vec(),
            ciphertext,
        })
    }

    /// Encrypted Loro updates strictly after `from`, bounded by `to`:
    /// the body of a *delta* snapshot (`spec/sync-protocol.md`
    /// §"Snapshot orchestration"). Exported by id span — exactly the
    /// operations in `to` that are not in `from` — so nothing outside
    /// `(from, to]` leaks in; in particular no unsent local operation
    /// past `to = server_known_vv`. A fresh peer that imports the full
    /// snapshot at `from` followed by this blob lands exactly at `to`.
    /// `from` must be included in `to`.
    pub fn delta_blob_between(
        &self,
        dek: &Dek,
        from: &VersionVector,
        to: &VersionVector,
    ) -> Result<EncryptedBlob, DocError> {
        if !to.includes_vv(from) {
            return Err(DocError::Invalid(
                "delta base is not included in the target frontier".into(),
            ));
        }
        let spans: Vec<IdSpan> = from
            .diff(to)
            .forward
            .into_iter()
            .map(|(peer, counter)| IdSpan { peer, counter })
            .collect();
        let plaintext = self.inner.export(ExportMode::updates_in_range(spans))?;
        let (ciphertext, nonce) = dek.seal(&plaintext)?;
        Ok(EncryptedBlob {
            nonce: nonce.to_vec(),
            ciphertext,
        })
    }

    /// Encrypted Loro updates holding exactly the given id spans
    /// (`(peer, start, end)`: the ops `start+1..=end` of `peer`): the
    /// body of a push. The blob declares those spans and nothing else,
    /// which is what a receiver checks its header against.
    pub fn export_spans(
        &self,
        dek: &Dek,
        spans: &[(u64, i32, i32)],
    ) -> Result<EncryptedBlob, DocError> {
        let spans: Vec<IdSpan> = spans
            .iter()
            .map(|&(peer, start, end)| IdSpan::new(peer, start, end))
            .collect();
        let plaintext = self.inner.export(ExportMode::updates_in_range(spans))?;
        let (ciphertext, nonce) = dek.seal(&plaintext)?;
        Ok(EncryptedBlob {
            nonce: nonce.to_vec(),
            ciphertext,
        })
    }

    /// Mark the local view as "everything currently in oplog is now
    /// durably captured in the WAL." Caller-friendly shortcut for the
    /// common synchronous case (CLI tests). The replica uses
    /// `mark_persisted_at` instead so a mutation committed between the
    /// export and the durable append isn't silently included in the
    /// advance.
    pub fn mark_persisted(&mut self) {
        let vv = self.inner.oplog_vv();
        self.last_persisted_vv.merge(&vv);
    }

    /// Encoded current oplog VersionVector. The browser oplog adapter
    /// (`spec/local-storage.md`) keeps the VV captured after the previous
    /// commit and asks for everything strictly after it on the next
    /// commit — that delta is what the oplog row stores.
    pub fn oplog_vv_bytes(&self) -> Vec<u8> {
        self.inner.oplog_vv().encode()
    }

    /// Export Loro updates strictly after `from_vv_bytes`. Returns the
    /// raw plaintext update blob (the JS layer encrypts it before
    /// writing to IndexedDB). Decoupled from `pending_export` because
    /// the oplog frontier is independent of the sync push frontier — a
    /// freshly committed local op needs to land in the oplog before it's
    /// considered durable, regardless of whether the server has it.
    pub fn export_updates_after_bytes(&self, from_vv_bytes: &[u8]) -> Result<Vec<u8>, DocError> {
        // Empty input means "from genesis" — convenient cursor for the
        // first oplog append on a fresh-signup boot, before any
        // `oplog_vv_bytes()` has been captured. (Loro's wire encoding of
        // an empty VV is one byte `[0]`; an empty slice would otherwise
        // fail decode.)
        let vv = if from_vv_bytes.is_empty() {
            VersionVector::default()
        } else {
            VersionVector::decode(from_vv_bytes).map_err(|e| DocError::Loro(e.to_string()))?
        };
        self.export_updates_after(&vv)
    }

    /// Plaintext Loro updates strictly after `from`: the typed form of
    /// [`Doc::export_updates_after_bytes`], for in-process consumers
    /// that keep a `VersionVector` rather than its encoding. Empty when `from`
    /// already covers the oplog.
    pub fn export_updates_after(&self, from: &VersionVector) -> Result<Vec<u8>, DocError> {
        if from.includes_vv(&self.inner.oplog_vv()) {
            return Ok(Vec::new());
        }
        Ok(self.inner.export(ExportMode::updates(from))?)
    }

    /// Apply one oplog replay blob without rebuilding disposable indexes.
    /// Boot callers replay every stored blob through this method and call
    /// [`Doc::finish_oplog_replay`] exactly once afterward, avoiding an
    /// O(items × replay_rows) index rebuild.
    ///
    /// Tagged `"remote"` so the per-session UndoManager skips historical
    /// operations; reloading a tab must not resurrect undoable steps.
    pub fn replay_oplog_update(&mut self, plaintext: &[u8]) -> Result<(), DocError> {
        self.inner.import_with(plaintext, "remote")?;
        Ok(())
    }

    /// Finalize a silent boot replay. Rebuilds the disposable item index
    /// once after every snapshot/tail blob has landed and discards any
    /// domain events: historical state is materialized explicitly by the
    /// attaching UI, not presented as live mutations.
    pub fn finish_oplog_replay(&self) {
        // Replayed rows may carry the local peer's own history;
        // re-bind the UndoManager at the post-replay frontier so the
        // first local commit's undo span starts here, not at counter 0.
        self.rearm_undo();
        self.rebuild_index();
        if let Ok(mut capture) = self.diff_capture.lock() {
            capture.mode = DiffCaptureMode::None;
            capture.diffs.clear();
        }
        if let Ok(mut events) = self.events.lock() {
            events.clear();
        }
    }

    /// Convenience for a one-blob replay. Multi-row boot paths should use
    /// [`Doc::replay_oplog_update`] + [`Doc::finish_oplog_replay`] instead.
    ///
    /// Does *not* advance `last_persisted_vv`. Whether the original local
    /// commit reached the server before the crash is unknowable from
    /// disk; the next push retries, and Loro / the server dedupe.
    pub fn import_oplog_updates(&mut self, plaintext: &[u8]) -> Result<(), DocError> {
        self.replay_oplog_update(plaintext)?;
        self.finish_oplog_replay();
        Ok(())
    }

    /// Merge `vv` into `last_persisted_vv`. Pair with `oplog_vv()`
    /// captured at the moment of the export — once the exported bytes
    /// are durably appended to the WAL, this advances only past the
    /// ops the append actually covered, leaving any concurrently
    /// committed local mutations in the uncaptured set.
    pub fn mark_persisted_at(&mut self, vv: VersionVector) {
        self.last_persisted_vv.merge(&vv);
    }

    /// Decrypt and apply a peer update blob. Returns the blob's *declared*
    /// operation range (its decoded `partial_end_vv`) — the proof of
    /// which Loro ops the blob carries, independent of whether the
    /// import was a no-op duplicate. The replica merges this into its
    /// `server_known_vv`. `last_persisted_vv` advances by the same
    /// range (the replica WAL-logs the very same blob, and boot replay
    /// feeds stored rows back through this path).
    ///
    /// Translates the import's Loro container diffs (captured by the
    /// root subscription) into per-id `AppEvent`s, so a frame's cost is
    /// proportional to the ops it carries — never total doc size. Any
    /// diff shape the translator can't handle (or a bulk frame touching
    /// ≥ `DIFF_TRANSLATE_MAX_DIRTY` items) rebuilds the disposable index
    /// once and emits one `FullResync` control event.
    pub fn apply_remote(
        &mut self,
        dek: &Dek,
        blob: &EncryptedBlob,
    ) -> Result<VersionVector, DocError> {
        self.apply_remote_batch(dek, std::iter::once(blob))
    }

    /// Batch variant of [`Doc::apply_remote`]. Imports all blobs first,
    /// then translates once so catch-up batches don't pay per-op cost.
    /// Returns the union of every blob's declared operation range.
    pub fn apply_remote_batch<'a, I>(
        &mut self,
        dek: &Dek,
        blobs: I,
    ) -> Result<VersionVector, DocError>
    where
        I: IntoIterator<Item = &'a EncryptedBlob>,
    {
        self.import_translated(|doc| {
            let mut imported_vv = VersionVector::new();
            for blob in blobs {
                imported_vv.merge(&doc.import_remote_blob(dek, blob)?);
            }
            Ok(imported_vv)
        })
    }

    /// As [`Doc::apply_remote_batch`], for blobs that arrive with a
    /// header the server could not check: each blob is decrypted, the
    /// range it declares is handed to `accept` with its index, and it is
    /// imported only if `accept` returns true. Returns, per blob,
    /// whether it was imported. One translation for the whole batch.
    pub fn apply_remote_checked<'a, I, F>(
        &mut self,
        dek: &Dek,
        blobs: I,
        mut accept: F,
    ) -> Result<Vec<bool>, DocError>
    where
        I: IntoIterator<Item = &'a EncryptedBlob>,
        F: FnMut(usize, &BlobRange) -> bool,
    {
        let mut imported = Vec::new();
        self.import_translated(|doc| {
            for (i, blob) in blobs.into_iter().enumerate() {
                imported.push(doc.import_remote_blob_if(dek, blob, |range| accept(i, range))?);
            }
            Ok(VersionVector::new())
        })?;
        Ok(imported)
    }

    /// Run `import` under diff capture and translate what it changed
    /// into `AppEvent`s: the capture / undo-rearm / fallback
    /// choreography around a remote import.
    fn import_translated(
        &mut self,
        import: impl FnOnce(&mut Self) -> Result<VersionVector, DocError>,
    ) -> Result<VersionVector, DocError> {
        let pre_lists: Vec<ListView> = self.all_lists();
        let pre_settings = self.get_settings();
        let pre_peer_counter = self.local_peer_counter();
        self.begin_diff_capture(DiffCaptureMode::Import);

        let result = import(self);
        let diffs = self.finish_diff_capture();
        // A blob advancing the *local* peer's counter is this device's
        // own history arriving by import (boot replay, reused peer
        // slot); the UndoManager must re-bind past it or the next local
        // commit's undo step swallows it. Applies on the error path too:
        // earlier blobs in the batch may have landed.
        if self.local_peer_counter() != pre_peer_counter {
            self.rearm_undo();
        }
        let imported_vv = match result {
            Ok(vv) => vv,
            Err(e) => {
                // A batch may have applied earlier blobs before a later
                // one failed — resync events for whatever landed, then
                // surface the error.
                self.emit_diff_fallback();
                return Err(e);
            }
        };
        if self
            .translate_captured_diffs(diffs, &pre_lists, &pre_settings)
            .is_err()
        {
            self.emit_diff_fallback();
        }
        Ok(imported_vv)
    }

    /// Translate captured import or undo diffs into surgical `AppEvent`s
    /// and incremental index updates. Errors are not failures — they
    /// mean "this frame is beyond the fast path" and the caller falls
    /// back to `emit_diff_fallback`. Phase 1 plans everything against
    /// clones (no state touched), so an abort leaves the index coherent
    /// for the fallback's pre/post reasoning.
    fn translate_captured_diffs(
        &self,
        diffs: Vec<CapturedDiff>,
        pre_lists: &[ListView],
        pre_settings: &SettingsView,
    ) -> Result<(), ()> {
        // ---- Phase 1: plan (read-only) ----
        let mut lists_dirty = false;
        let mut settings_dirty = false;
        let mut focus_dirty = false;
        let mut place_alerts_dirty = false;
        let mut files_dirty = HashSet::<String>::new();
        let mut upserts = HashSet::<String>::new();
        let mut removals = HashSet::<String>::new();
        let mut map_dirty = HashMap::<ContainerID, HashSet<String>>::new();
        // list id → shadow clone with this frame's positional ops applied.
        let mut shadows = HashMap::<String, Vec<Option<OrderEntry>>>::new();
        // list id → item ids whose entries were (re)inserted this frame:
        // the actively-moved candidates for minimal event emission.
        let mut active: HashMap<String, HashSet<String>> = HashMap::new();
        let mut entry_churn = 0usize;
        // Text diffs per item container, in frame order, for the
        // subscribed-editor delta stream.
        let mut text_deltas: HashMap<ContainerID, Vec<Vec<TextDelta>>> = HashMap::new();

        {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            for diff in diffs {
                match diff {
                    CapturedDiff::Opaque => return Err(()),
                    CapturedDiff::Lists => lists_dirty = true,
                    CapturedDiff::Settings => settings_dirty = true,
                    CapturedDiff::Focus => focus_dirty = true,
                    CapturedDiff::PlaceAlerts => place_alerts_dirty = true,
                    CapturedDiff::Files { ids } => files_dirty.extend(ids),
                    CapturedDiff::ItemsRoot { upserted, removed } => {
                        upserts.extend(upserted);
                        removals.extend(removed);
                    }
                    CapturedDiff::ItemMap { container, keys } => {
                        map_dirty.entry(container).or_default().extend(keys);
                    }
                    CapturedDiff::ItemText {
                        container,
                        key,
                        delta,
                    } => {
                        map_dirty.entry(container.clone()).or_default().insert(key);
                        text_deltas.entry(container).or_default().push(delta);
                    }
                    // `order/inbox` is dead (`spec/inbox-plan.md`): an
                    // old client's writes there project nothing.
                    CapturedDiff::Order { list_id, .. } if list_id == LIST_INBOX => {}
                    CapturedDiff::Order { list_id, ops } => {
                        let shadow = shadows.entry(list_id.clone()).or_insert_with(|| {
                            guard.raw_orders.get(&list_id).cloned().unwrap_or_default()
                        });
                        let mut pos = 0usize;
                        for op in ops {
                            match op {
                                CapturedListItem::Retain(n) => {
                                    pos = pos.checked_add(n).ok_or(())?;
                                    if pos > shadow.len() {
                                        return Err(());
                                    }
                                }
                                CapturedListItem::Delete(n) => {
                                    if pos + n > shadow.len() {
                                        return Err(());
                                    }
                                    entry_churn += n;
                                    shadow.drain(pos..pos + n);
                                }
                                CapturedListItem::Insert(vals) => {
                                    for v in vals {
                                        let entry = v.as_deref().and_then(OrderEntry::parse);
                                        if let Some(e) = &entry {
                                            active
                                                .entry(list_id.clone())
                                                .or_default()
                                                .insert(e.item_id.clone());
                                        }
                                        shadow.insert(pos.min(shadow.len()), entry);
                                        pos += 1;
                                        entry_churn += 1;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        // A key both deleted and re-set within the frame coalesces to
        // its final state in the map diff; treat re-adds as upserts.
        removals.retain(|id| !upserts.contains(id));

        // The shadows must land exactly on the post-import containers,
        // or our positional reasoning was wrong somewhere — resync.
        for (list_id, shadow) in &shadows {
            if shadow.len() != self.order_list(list_id).len() {
                return Err(());
            }
        }

        // Resolve map-dirty containers to item ids. Upserted ids get
        // full-state events anyway; deleted containers are fine iff the
        // frame also removed them.
        let mut dirty_keys_by_id = HashMap::<String, HashSet<String>>::new();
        let mut text_deltas_by_id = HashMap::<String, Vec<Vec<TextDelta>>>::new();
        for (cid, keys) in map_dirty {
            let map = self.inner.get_map(cid.clone());
            let Some(id) = read_string(&map, KEY_ID) else {
                continue;
            };
            if removals.contains(&id) || upserts.contains(&id) {
                continue;
            }
            if let Some(deltas) = text_deltas.remove(&cid) {
                text_deltas_by_id.insert(id.clone(), deltas);
            }
            dirty_keys_by_id.entry(id).or_default().extend(keys);
        }

        if upserts.len() + removals.len() + dirty_keys_by_id.len() + entry_churn
            >= DIFF_TRANSLATE_MAX_DIRTY
        {
            return Err(());
        }

        // The live list ids after the frame. An item whose list row
        // appeared or vanished without its own location changing is an
        // orphan folding into or out of Inbox (`spec/inbox-plan.md`
        // "Membership"): rare (a concurrent delete, or undoing one), so
        // that frame takes the rebuild. Other dirty keys on the item
        // (a text edit in the same frame) don't count: only a location
        // change makes the per-item plan emit the list change.
        let post_live: Option<HashSet<String>> = if lists_dirty {
            let post: HashSet<String> = self.all_lists().into_iter().map(|l| l.id).collect();
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            if post != guard.live_lists {
                let flipped: HashSet<&String> =
                    post.symmetric_difference(&guard.live_lists).collect();
                let stranded = guard.meta.iter().any(|(id, m)| {
                    flipped.contains(&m.located_in)
                        && !upserts.contains(id)
                        && !removals.contains(id)
                        && !dirty_keys_by_id
                            .get(id)
                            .is_some_and(|keys| keys.contains(KEY_LOCATION))
                });
                // A list row coming back (undoing a delete) finds its
                // abandoned order container still populated; the index
                // never loaded it, so take the rebuild.
                let reloaded = post
                    .difference(&guard.live_lists)
                    .any(|id| !self.order_list(id).is_empty());
                if stranded || reloaded {
                    return Err(());
                }
                Some(post)
            } else {
                None
            }
        } else {
            None
        };
        // An order container whose list row is gone projects nothing:
        // drop this frame's ops on it, as `compute_index` never loads it.
        {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            let live = post_live.as_ref().unwrap_or(&guard.live_lists);
            shadows.retain(|l, _| is_reserved_list(l) || live.contains(l));
            active.retain(|l, _| is_reserved_list(l) || live.contains(l));
        }

        // Per-item change plan: old meta from the index, new meta from
        // the post-import doc.
        struct Change {
            old: Option<ItemMeta>,
            new: Option<ItemMeta>,
            keys: HashSet<String>,
            brand_new: bool,
        }
        let mut changes = HashMap::<String, Change>::new();
        {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            let live = post_live.as_ref().unwrap_or(&guard.live_lists);
            let resolve = |mut m: ItemMeta| {
                m.list_id = effective_list(live, &m.located_in);
                m
            };
            let items = self.items();
            for id in &upserts {
                let Some(map) = item_map_of(&items, id) else {
                    return Err(());
                };
                let old = guard.meta.get(id).cloned();
                let brand_new = old.is_none();
                // A re-set of an existing container (undo/redo shapes)
                // is translated as "everything may have changed".
                let keys: HashSet<String> = if brand_new {
                    HashSet::new()
                } else {
                    [
                        KEY_TEXT,
                        KEY_NOTES,
                        KEY_ASSIGNEE,
                        KEY_SUBTASKS,
                        KEY_WHEN,
                        KEY_WHEN_SUGGESTED,
                        KEY_EVENT,
                        KEY_DURATION,
                        KEY_PLACE,
                        KEY_LIFECYCLE,
                        KEY_STARTED_AT,
                        KEY_DONE_AT,
                        KEY_BINNED_AT,
                        KEY_LOCATION,
                        KEY_INBOX_AT,
                    ]
                    .into_iter()
                    .map(str::to_string)
                    .collect()
                };
                changes.insert(
                    id.clone(),
                    Change {
                        old,
                        new: Some(resolve(item_meta(&map))),
                        keys,
                        brand_new,
                    },
                );
            }
            for (id, keys) in dirty_keys_by_id {
                let Some(map) = item_map_of(&items, &id) else {
                    return Err(());
                };
                changes.insert(
                    id.clone(),
                    Change {
                        old: guard.meta.get(&id).cloned(),
                        new: Some(resolve(item_meta(&map))),
                        keys,
                        brand_new: false,
                    },
                );
            }
            for id in &removals {
                changes.insert(
                    id.clone(),
                    Change {
                        old: guard.meta.get(id).cloned(),
                        new: None,
                        keys: HashSet::new(),
                        brand_new: false,
                    },
                );
            }
        }

        let mut affected: HashSet<String> = shadows.keys().cloned().collect();
        for c in changes.values() {
            if let Some(o) = &c.old {
                affected.insert(o.list_id.clone());
            }
            if let Some(n) = &c.new {
                affected.insert(n.list_id.clone());
            }
        }

        // ---- Phase 2: commit index ----
        let (pre_open, post_open) = {
            let mut guard = self.item_index.lock().expect("item index mutex poisoned");
            let pre: HashMap<String, Vec<String>> = affected
                .iter()
                .map(|l| {
                    (
                        l.clone(),
                        guard.open_by_list.get(l).cloned().unwrap_or_default(),
                    )
                })
                .collect();
            if let Some(live) = post_live {
                let gone: Vec<String> = guard.live_lists.difference(&live).cloned().collect();
                for l in gone {
                    guard.raw_orders.remove(&l);
                }
                guard.live_lists = live;
            }
            for (id, c) in &changes {
                match &c.new {
                    Some(m) => guard.set_meta(id, m.clone()),
                    None => guard.remove_item(id),
                }
            }
            for (l, shadow) in shadows {
                guard.raw_orders.insert(l, shadow);
            }
            let mut post = HashMap::new();
            for l in &affected {
                post.insert(l.clone(), guard.refresh_open(l));
            }
            (pre, post)
        };
        // The items whose attachments this frame changed: the owners
        // of the touched entries before and after it.
        let mut file_items = HashSet::<String>::new();
        if !files_dirty.is_empty() {
            let owners = |doc: &Self, into: &mut HashSet<String>| {
                let guard = doc.file_index.lock().expect("file index mutex poisoned");
                into.extend(
                    files_dirty
                        .iter()
                        .filter_map(|f| guard.owner.get(f).cloned()),
                );
            };
            owners(self, &mut file_items);
            self.rebuild_file_index();
            owners(self, &mut file_items);
        }

        // ---- Phase 3: events ----
        let view_of = |id: &str| -> Result<ItemView, ()> {
            let map = item_map_of(&self.items(), id).ok_or(())?;
            self.resolved_view(&map).ok_or(())
        };

        let mut removals_sorted: Vec<&String> = removals.iter().collect();
        removals_sorted.sort();
        for id in removals_sorted {
            self.push_event(AppEvent::ItemRemoved { id: id.clone() });
        }

        // Content + hidden-side events, in id order so event sequences
        // are deterministic. Live-side positional events are emitted by
        // the per-list walk below.
        let mut change_ids: Vec<&String> = changes.keys().collect();
        change_ids.sort();
        for id in change_ids {
            let c = &changes[id];
            let Some(new) = &c.new else { continue };
            let has = |k: &str| c.keys.contains(k);
            if !c.brand_new {
                let view = view_of(id)?;
                if has(KEY_TEXT) {
                    self.push_event(AppEvent::ItemTextChanged {
                        id: id.clone(),
                        text: view.text.clone(),
                    });
                }
                if has(KEY_NOTES) {
                    self.push_event(AppEvent::ItemNotesChanged {
                        id: id.clone(),
                        notes: view.notes.clone(),
                    });
                    let deltas = text_deltas_by_id.get(id).map(Vec::as_slice).unwrap_or(&[]);
                    self.emit_notes_delta(id, deltas, &view.notes);
                }
                if has(KEY_ASSIGNEE) {
                    self.push_event(AppEvent::ItemAssigneeChanged {
                        id: id.clone(),
                        assignee: view.assignee.clone(),
                    });
                }
                if has(KEY_SUBTASKS) {
                    self.push_event(AppEvent::ItemSubtasksChanged {
                        id: id.clone(),
                        subtasks: view.subtasks.clone(),
                    });
                }
                // A date cleared on an Inbox item brings it back into
                // Inbox's Open projection: the per-list walk reports
                // that one, with its position.
                if has(KEY_WHEN) && !entered_by_date(c.old.as_ref(), new, &c.keys) {
                    self.push_event(AppEvent::ItemWhenChanged {
                        id: id.clone(),
                        when_zone: zone_of(&view.when_zoned),
                        when: view.when.clone(),
                        open_index: None,
                    });
                }
                if c.old.as_ref().is_some_and(|o| o.event != new.event) {
                    self.push_event(AppEvent::ItemEventChanged {
                        id: id.clone(),
                        event: new.event,
                    });
                }
                if has(KEY_WHEN_SUGGESTED) {
                    self.push_event(AppEvent::ItemWhenSuggestedChanged {
                        id: id.clone(),
                        when_suggested: view.when_suggested.clone(),
                    });
                }
                if has(KEY_DURATION) {
                    self.push_event(AppEvent::ItemDurationChanged {
                        id: id.clone(),
                        duration: view.duration,
                    });
                }
                if has(KEY_PLACE) {
                    self.push_event(AppEvent::ItemPlaceChanged {
                        id: id.clone(),
                        place: view.place.clone(),
                    });
                }
                // An open→open workflow flip (the register alone, e.g.
                // Backlog → In Progress) changes the item's lane but not
                // its order, so the per-list walk emits nothing for it —
                // surface the lifecycle here. Hidden↔open transitions are
                // emitted by the walk / hidden paths instead.
                let was_listed = c.old.as_ref().is_some_and(ItemMeta::listed);
                let was_open = was_listed;
                if new.listed()
                    && was_open
                    && (has(KEY_LIFECYCLE)
                        || has(KEY_STARTED_AT)
                        || has(KEY_DONE_AT)
                        || has(KEY_BINNED_AT))
                {
                    let open_index = post_open
                        .get(&new.list_id)
                        .and_then(|arr| arr.iter().position(|x| x == id));
                    self.push_event(AppEvent::ItemLifecycleChanged {
                        id: id.clone(),
                        state: view.state,
                        lifecycle_at: view.lifecycle_at,
                        started_at: view.started_at,
                        done_at: view.done_at,
                        binned_at: view.binned_at,
                        open_index,
                    });
                }
            }
            let left_list = c.old.as_ref().is_some_and(|o| o.list_id != new.list_id);
            if new.listed() {
                // Live cross-list movers get their leave-signal *before*
                // any per-list walk: the consumer removes the item from
                // the source array now (appending it to the target), so
                // walks over the source list never reposition around a
                // ghost. The target walk repositions the item via an
                // ordinary `ItemMoved` candidate.
                if !c.brand_new && has(KEY_LOCATION) && left_list {
                    self.push_event(AppEvent::ItemListChanged {
                        id: id.clone(),
                        list_id: new.list_id.clone(),
                        open_index: None,
                    });
                }
                continue;
            }
            let view = view_of(id)?;
            if c.brand_new {
                self.push_event(AppEvent::ItemAdded {
                    id: view.id,
                    list_id: view.list_id,
                    text: view.text,
                    notes: view.notes,
                    created_at: view.created_at,
                    created_by: view.created_by,
                    assignee: view.assignee,
                    subtasks: view.subtasks,
                    files: view.files,
                    state: view.state,
                    lifecycle_at: view.lifecycle_at,
                    started_at: view.started_at,
                    done_at: view.done_at,
                    binned_at: view.binned_at,
                    when_zone: zone_of(&view.when_zoned),
                    when: view.when,
                    when_suggested: view.when_suggested,
                    event: view.event,
                    duration: view.duration,
                    place: view.place,
                    open_index: None,
                });
                continue;
            }
            if has(KEY_LIFECYCLE) || has(KEY_STARTED_AT) || has(KEY_DONE_AT) || has(KEY_BINNED_AT) {
                self.push_event(AppEvent::ItemLifecycleChanged {
                    id: id.clone(),
                    state: view.state,
                    lifecycle_at: view.lifecycle_at,
                    started_at: view.started_at,
                    done_at: view.done_at,
                    binned_at: view.binned_at,
                    open_index: None,
                });
            }
            if has(KEY_LOCATION) && left_list {
                self.push_event(AppEvent::ItemListChanged {
                    id: id.clone(),
                    list_id: new.list_id.clone(),
                    open_index: None,
                });
            }
        }

        // Attachments. An item this frame brought in carries its files
        // on its `ItemAdded`; one it removed, or that is not here, has
        // no row to update.
        let mut file_items: Vec<&String> = file_items.iter().collect();
        file_items.sort();
        for id in file_items {
            if changes
                .get(id)
                .is_some_and(|c| c.brand_new || c.new.is_none())
                || self.find_item(id).is_err()
            {
                continue;
            }
            self.push_event(AppEvent::ItemFilesChanged {
                id: id.clone(),
                files: self.files_of(id),
            });
        }

        // Per-list open walk: minimal ascending remove+insert event
        // plan, verified by replaying it the way a naive consumer does.
        let mut affected_sorted: Vec<&String> = affected.iter().collect();
        affected_sorted.sort();
        let mut planned: Vec<(usize, String, AppEvent)> = Vec::new();
        for list in affected_sorted {
            let pre = &pre_open[list.as_str()];
            let post = &post_open[list.as_str()];
            let post_set: HashSet<&String> = post.iter().collect();
            let base: Vec<&String> = pre.iter().filter(|id| post_set.contains(id)).collect();
            let post_pos: HashMap<&String, usize> =
                post.iter().enumerate().map(|(i, id)| (id, i)).collect();

            // Insert-type ids: not in the consumer's array yet; their
            // typed event both inserts and positions them.
            let mut insert_type: HashMap<&String, AppEvent> = HashMap::new();
            for (i, id) in post.iter().enumerate() {
                let Some(c) = changes.get(id) else { continue };
                let Some(new) = &c.new else { continue };
                if !new.listed() || new.list_id != *list {
                    continue;
                }
                if c.brand_new {
                    let view = view_of(id)?;
                    insert_type.insert(
                        id,
                        AppEvent::ItemAdded {
                            id: view.id,
                            list_id: view.list_id,
                            text: view.text,
                            notes: view.notes,
                            created_at: view.created_at,
                            created_by: view.created_by,
                            assignee: view.assignee,
                            subtasks: view.subtasks,
                            files: view.files,
                            state: view.state,
                            lifecycle_at: view.lifecycle_at,
                            started_at: view.started_at,
                            done_at: view.done_at,
                            binned_at: view.binned_at,
                            when_zone: zone_of(&view.when_zoned),
                            when: view.when,
                            when_suggested: view.when_suggested,
                            event: view.event,
                            duration: view.duration,
                            place: view.place,
                            open_index: Some(i),
                        },
                    );
                    continue;
                }
                // Hidden→open restores insert here. Cross-list movers
                // are *not* insert-type: their pre-walk leave-signal
                // `ItemListChanged` already appended them to this list
                // on the consumer, so an `ItemMoved` candidate
                // repositions them like any other id.
                let shown = c.old.as_ref().is_some_and(|o| !o.listed());
                if shown && (c.keys.contains(KEY_LIFECYCLE) || c.keys.contains(KEY_BINNED_AT)) {
                    let view = view_of(id)?;
                    insert_type.insert(
                        id,
                        AppEvent::ItemLifecycleChanged {
                            id: id.clone(),
                            state: view.state,
                            lifecycle_at: view.lifecycle_at,
                            started_at: view.started_at,
                            done_at: view.done_at,
                            binned_at: view.binned_at,
                            open_index: Some(i),
                        },
                    );
                } else if entered_by_date(c.old.as_ref(), new, &c.keys) {
                    // An Inbox item whose date was cleared.
                    let view = view_of(id)?;
                    insert_type.insert(
                        id,
                        AppEvent::ItemWhenChanged {
                            id: id.clone(),
                            when_zone: zone_of(&view.when_zoned),
                            when: view.when,
                            open_index: Some(i),
                        },
                    );
                }
            }

            // Candidate move set: start minimal (this frame's actively
            // re-inserted entries), widen to every position-changed id
            // if the minimal replay doesn't reconstruct the post state.
            // The simulation models the consumer exactly: one
            // remove-then-insert-at-open_index per event, applied
            // sequentially in emission (ascending post) order.
            let simulate = |cands: &HashSet<&String>| -> bool {
                let mut arr: Vec<&String> = base
                    .iter()
                    .filter(|id| !insert_type.contains_key(**id))
                    .copied()
                    .collect();
                let mut ops: Vec<(usize, &String)> = insert_type
                    .keys()
                    .copied()
                    .chain(cands.iter().copied())
                    .filter_map(|id| post_pos.get(id).map(|p| (*p, id)))
                    .collect();
                ops.sort_unstable();
                ops.dedup();
                for (p, id) in ops {
                    arr.retain(|x| *x != id);
                    arr.insert(p.min(arr.len()), id);
                }
                arr.len() == post.len() && arr.iter().zip(post.iter()).all(|(a, b)| *a == b)
            };

            let minimal: HashSet<&String> = active
                .get(list.as_str())
                .into_iter()
                .flatten()
                .filter(|id| post_set.contains(*id) && !insert_type.contains_key(*id))
                .collect();
            let candidates = if simulate(&minimal) {
                minimal
            } else {
                // Widen to every id whose surviving-relative position
                // changed; ascending remove+insert of that whole set is
                // the proven reconstruction. Bail to FullResync when
                // the event volume would exceed the surgical budget or
                // the replay still doesn't line up.
                let base_pos: HashMap<&String, usize> =
                    base.iter().enumerate().map(|(i, id)| (*id, i)).collect();
                let mut widened = HashSet::new();
                for (i, id) in post.iter().enumerate() {
                    if insert_type.contains_key(id) {
                        continue;
                    }
                    if base_pos.get(id).copied() != Some(i) {
                        widened.insert(id);
                    }
                }
                if widened.len() + planned.len() >= DIFF_TRANSLATE_MAX_DIRTY {
                    return Err(());
                }
                if !simulate(&widened) {
                    return Err(());
                }
                widened
            };

            for (i, id) in post.iter().enumerate() {
                if let Some(ev) = insert_type.remove(id) {
                    planned.push((i, list.clone(), ev));
                } else if candidates.contains(id) {
                    planned.push((
                        i,
                        list.clone(),
                        AppEvent::ItemMoved {
                            id: id.clone(),
                            open_index: Some(i),
                        },
                    ));
                }
            }
        }
        if planned.len() + removals.len() >= DIFF_TRANSLATE_MAX_DIRTY {
            return Err(());
        }
        for (_, _, ev) in planned {
            self.push_event(ev);
        }

        if lists_dirty || settings_dirty {
            let mut emitted = Vec::new();
            if settings_dirty {
                diff_settings(pre_settings, &self.get_settings(), &mut emitted);
            }
            if lists_dirty {
                diff_lists(pre_lists, &self.all_lists(), &mut emitted);
            }
            for ev in emitted {
                self.push_event(ev);
            }
        }

        if focus_dirty {
            self.push_event(AppEvent::FocusChanged);
        }
        if place_alerts_dirty {
            self.push_event(AppEvent::PlaceAlertsChanged);
        }
        Ok(())
    }

    /// Whole-doc fallback for frames the translator declined. Rebuild the
    /// disposable index, then emit one control signal. Consumers fetch the
    /// current snapshot once; they are never flooded with N synthetic adds.
    fn emit_diff_fallback(&self) {
        self.rebuild_index();
        // Subscribed editors re-subscribe on `FullResync` (which resets
        // their shadow); refresh here too so a consumer that only
        // re-reads the string still converts later deltas correctly.
        {
            let items = self.items();
            let mut shadows = self
                .notes_shadows
                .lock()
                .expect("notes shadows mutex poisoned");
            for (id, shadow) in shadows.iter_mut() {
                if let Some(map) = item_map_of(&items, id) {
                    *shadow = read_text(&map, KEY_NOTES).unwrap_or_default();
                }
            }
        }
        let mut events = self.events.lock().expect("events mutex poisoned");
        events.clear();
        events.push_back(AppEvent::FullResync);
    }

    // ---------- undo / redo ----------

    /// Undo the most recent eligible local commit. Remote-applied ops
    /// are filtered out by origin prefix and never enter the stack.
    /// Returns `true` if a step was applied. Loro's emitted container
    /// diffs are translated into surgical `AppEvent`s; unusual or bulk
    /// shapes retain the whole-document correctness fallback.
    pub fn undo(&self) -> Result<bool, DocError> {
        self.apply_undo_op(|um| um.undo())
    }

    /// Redo the most recently undone step.
    pub fn redo(&self) -> Result<bool, DocError> {
        self.apply_undo_op(|um| um.redo())
    }

    pub fn can_undo(&self) -> bool {
        self.undo.lock().map(|um| um.can_undo()).unwrap_or(false)
    }

    pub fn can_redo(&self) -> bool {
        self.undo.lock().map(|um| um.can_redo()).unwrap_or(false)
    }

    /// Steps on the undo stack: one per eligible local commit, never
    /// capped. A host that groups several commits into one user action
    /// (the CLI's engine loop) diffs this around the action; a drop
    /// below what it last saw means the stack was rearmed (a hard
    /// delete, a same-peer import) and its record of it is void.
    pub fn undo_count(&self) -> usize {
        self.undo.lock().map(|um| um.undo_count()).unwrap_or(0)
    }

    /// Steps on the redo stack; see [`undo_count`](Self::undo_count).
    pub fn redo_count(&self) -> usize {
        self.undo.lock().map(|um| um.redo_count()).unwrap_or(0)
    }

    fn apply_undo_op<F>(&self, op: F) -> Result<bool, DocError>
    where
        F: FnOnce(&mut UndoManager) -> loro::LoroResult<bool>,
    {
        let pre_lists: Vec<ListView> = self.all_lists();
        let pre_settings = self.get_settings();
        self.begin_diff_capture(DiffCaptureMode::Undo);
        let result = {
            let mut um = self.undo.lock().expect("undo mutex poisoned");
            op(&mut um)
        };
        let diffs = self.finish_diff_capture();
        let did = result?;
        if did
            && self
                .translate_captured_diffs(diffs, &pre_lists, &pre_settings)
                .is_err()
        {
            self.emit_diff_fallback();
        }
        Ok(did)
    }

    // ---------- event queue ----------

    /// Pop the next domain event, FIFO. UI consumers drain this on each
    /// replica tick. See `snapshot_events` for the synthetic backfill
    /// emitted on first attach.
    pub fn pop_event(&self) -> Option<AppEvent> {
        self.events.lock().ok()?.pop_front()
    }

    /// Drain everything currently queued.
    pub fn drain_events(&self) -> Vec<AppEvent> {
        self.events
            .lock()
            .map(|mut q| q.drain(..).collect())
            .unwrap_or_default()
    }

    /// Synthetic event burst for current state. A fresh consumer calls
    /// this once on attach to materialize lists + items via the same
    /// dispatcher it uses for live deltas — no separate "load initial"
    /// code path.
    pub fn snapshot_events(&self) -> Vec<AppEvent> {
        let mut out = Vec::new();
        out.push(settings_changed(&self.get_settings()));
        let lists = self.all_lists();
        for (idx, list) in lists.iter().enumerate() {
            out.push(AppEvent::ListAdded {
                id: list.id.clone(),
                name: list.name.clone(),
                created_at: list.created_at,
                archived_at: list.archived_at,
                parent: list.parent.clone(),
                index: idx,
            });
        }
        // Walking the canonical grouped order means a per-list counter
        // yields each open item's position in its list's open projection.
        let mut open_counters = HashMap::<String, usize>::new();
        for item in self.iter_items() {
            let open_index = if item.is_listed() {
                let counter = open_counters.entry(item.list_id.clone()).or_insert(0);
                let i = *counter;
                *counter += 1;
                Some(i)
            } else {
                None
            };
            out.push(AppEvent::ItemAdded {
                id: item.id,
                list_id: item.list_id,
                text: item.text,
                notes: item.notes,
                created_at: item.created_at,
                created_by: item.created_by,
                assignee: item.assignee,
                subtasks: item.subtasks,
                files: item.files,
                state: item.state,
                lifecycle_at: item.lifecycle_at,
                started_at: item.started_at,
                done_at: item.done_at,
                binned_at: item.binned_at,
                when_zone: zone_of(&item.when_zoned),
                when: item.when,
                when_suggested: item.when_suggested,
                event: item.event,
                duration: item.duration,
                place: item.place,
                open_index,
            });
        }
        out
    }

    fn push_event(&self, ev: AppEvent) {
        if let Ok(mut idx) = self.search.lock() {
            idx.note_event(&ev);
        }
        if let Ok(mut q) = self.events.lock() {
            q.push_back(ev);
        }
    }

    // ---------- persistence ----------

    /// Serialize doc state + last-pushed VV. Encoding is msgpack —
    /// small, additively evolvable, and matches the wire format used
    /// everywhere else.
    pub fn save(&self) -> Result<Vec<u8>, DocError> {
        let snapshot = self.inner.export(ExportMode::Snapshot)?;
        let envelope = LocalState {
            version: 1,
            snapshot,
            last_persisted_vv: self.last_persisted_vv.encode(),
        };
        Ok(rmp_serde::to_vec_named(&envelope)?)
    }

    pub fn load(bytes: &[u8]) -> Result<Self, DocError> {
        let envelope: LocalState = rmp_serde::from_slice(bytes)?;
        let inner = LoroDoc::new();
        inner.import(&envelope.snapshot)?;
        let last_persisted_vv = VersionVector::decode(&envelope.last_persisted_vv)
            .map_err(|e| DocError::Loro(e.to_string()))?;
        let undo = Mutex::new(make_undo_manager(&inner));
        let item_index = Mutex::new(ProjectionIndex::default());
        // Subscribe *after* the snapshot import so the boot state
        // doesn't land in the gated diff buffer as one giant frame.
        let diff_capture = Arc::new(Mutex::new(DiffCapture::default()));
        let _diff_sub = inner.subscribe_root(make_diff_subscriber(diff_capture.clone()));
        let doc = Self {
            inner,
            last_persisted_vv,
            events: Mutex::new(VecDeque::new()),
            item_index,
            file_index: Mutex::new(FileIndex::default()),
            undo,
            diff_capture,
            notes_shadows: Mutex::new(HashMap::new()),
            search: Mutex::new(SearchIndex::new()),
            _diff_sub,
            author: None,
            personal: false,
        };
        doc.rebuild_index();
        Ok(doc)
    }

    // ---------- fingerprint ----------

    /// Logical-state hash. Stable across replicas at logical equality;
    /// used for convergence assertions in tests. Snapshot bytes are
    /// *not* stable (Loro stores per-replica metadata), so we hash a
    /// canonical serialization of the visible item / list state. Items
    /// are hashed in the canonical grouped walk (`all_items`) so each
    /// list's resolved order — including hidden items' restore
    /// positions — is part of the hash.
    pub fn fingerprint(&self) -> [u8; 32] {
        let mut hasher = Sha256::new();
        let settings = self.get_settings();
        hasher.update(b"S");
        hash_str(&mut hasher, settings.doc_name.as_deref().unwrap_or(""));
        hasher.update((settings.calendar_hidden_docs.len() as u32).to_be_bytes());
        for d in &settings.calendar_hidden_docs {
            hash_str(&mut hasher, d);
        }
        // Lists: walk by stored order because ordering is part of the
        // logical state surfaced to users.
        let lists = self.all_lists();
        hasher.update(b"L");
        hasher.update((lists.len() as u32).to_be_bytes());
        for l in &lists {
            hash_str(&mut hasher, &l.id);
            hash_str(&mut hasher, &l.name);
            // Archive state is logical state (`spec/data-model.md`
            // "Archived lists") — replicas diverging on it must not
            // fingerprint equal.
            hash_opt_i64(&mut hasher, l.archived_at);
            hasher.update(l.created_at.to_be_bytes());
            // The resolved nesting is what every replica must agree on.
            hash_opt_str(&mut hasher, l.parent.as_deref());
        }
        // Items: canonical grouped walk order.
        let items: Vec<ItemView> = self.iter_items().collect();
        hasher.update(b"I");
        hasher.update((items.len() as u32).to_be_bytes());
        for i in &items {
            hash_str(&mut hasher, &i.id);
            hash_str(&mut hasher, &i.text);
            hash_str(&mut hasher, &i.notes);
            hash_str(&mut hasher, &i.list_id);
            // The resolved workflow register (state + at), the bin mask,
            // and the reflection stamps are all logical state
            // (`spec/data-model.md`).
            hasher.update([i.state as u8]);
            hasher.update(i.lifecycle_at.to_be_bytes());
            hasher.update([i.from_state.map_or(u8::MAX, |s| s as u8)]);
            // The register, not the device-local view of it.
            hash_opt_str(&mut hasher, i.when_stored());
            hash_opt_str(&mut hasher, i.when_suggested.as_deref());
            hasher.update([u8::from(i.event)]);
            hash_opt_i64(&mut hasher, i.duration.map(i64::from));
            hash_opt_place(&mut hasher, i.place.as_ref());
            hasher.update(i.created_at.to_be_bytes());
            hash_opt_i64(&mut hasher, i.started_at);
            hash_opt_i64(&mut hasher, i.done_at);
            hash_opt_i64(&mut hasher, i.binned_at);
            hash_opt_i64(&mut hasher, i.inbox_at);
            hash_opt_str(&mut hasher, i.assignee.as_deref());
            hasher.update((i.subtasks.len() as u32).to_be_bytes());
            for sub in &i.subtasks {
                hash_str(&mut hasher, &sub.id);
                hash_str(&mut hasher, &sub.text);
                hasher.update([u8::from(sub.done)]);
            }
        }
        // Attachments: every well-formed entry in id order, its owner,
        // key and purge mark included, whether or not the owner item
        // exists.
        let files = self.file_entries();
        hasher.update(b"A");
        hasher.update((files.len() as u32).to_be_bytes());
        for f in &files {
            hash_str(&mut hasher, &f.file.id);
            hash_str(&mut hasher, &f.item);
            hash_str(&mut hasher, &f.file.name);
            hash_str(&mut hasher, &f.file.mime);
            hasher.update(f.file.size.to_be_bytes());
            hasher.update(f.key);
            hasher.update(f.file.created_at.to_be_bytes());
            hash_opt_str(&mut hasher, f.file.created_by.as_deref());
            hash_opt_i64(&mut hasher, f.to_purge);
            hasher.update([u8::from(f.to_purge.is_some() && f.destroy)]);
        }
        // Focus: the curated order fixes logical state (`spec/focus.md`),
        // exactly as each list's resolved order does. Hash the raw
        // container contents in order so converged replicas match and a
        // reordered / diverged Focus is caught.
        let focus = self.focus_raw();
        hasher.update(b"F");
        hasher.update((focus.len() as u32).to_be_bytes());
        for s in &focus {
            hash_str(&mut hasher, s);
        }
        hasher.finalize().into()
    }

    // ---------- private ----------

    fn items(&self) -> LoroMap {
        self.inner.get_map(ROOT_ITEMS)
    }

    fn lists(&self) -> LoroMovableList {
        self.inner.get_movable_list(ROOT_LISTS)
    }

    fn settings_map(&self) -> LoroMap {
        self.inner.get_map(ROOT_SETTINGS)
    }

    fn files_map(&self) -> LoroMap {
        self.inner.get_map(ROOT_FILES)
    }

    /// One well-formed `files` entry, marked for purge or not.
    fn file_entry(&self, file_id: &str) -> Option<FileEntry> {
        let v = self.files_map().get(file_id)?;
        FileEntry::from_loro_value(file_id, v.as_value()?)
    }

    /// As [`file_entry`](Self::file_entry), for an entry not marked
    /// for purge: the only kind a view or a host's open path sees.
    fn live_file_entry(&self, file_id: &str) -> Option<FileEntry> {
        self.file_entry(file_id).filter(|e| e.to_purge.is_none())
    }

    /// Every well-formed `files` entry, marked ones included, in id
    /// order.
    fn file_entries(&self) -> Vec<FileEntry> {
        let map = self.files_map();
        let mut ids: Vec<String> = map.keys().map(|k| k.to_string()).collect();
        ids.sort();
        ids.iter().filter_map(|id| self.file_entry(id)).collect()
    }

    /// Recompute the [`FileIndex`] from the `files` container.
    fn rebuild_file_index(&self) {
        let mut idx = FileIndex::default();
        for entry in self.file_entries() {
            if entry.to_purge.is_some() {
                continue;
            }
            idx.owner.insert(entry.file.id.clone(), entry.item.clone());
            idx.by_item.entry(entry.item).or_default().push(entry.file);
        }
        for files in idx.by_item.values_mut() {
            files.sort_by(|a, b| (a.created_at, &a.id).cmp(&(b.created_at, &b.id)));
        }
        *self.file_index.lock().expect("file index mutex poisoned") = idx;
    }

    /// The attachments of `item_id`, in order; empty when it has none.
    fn files_of(&self, item_id: &str) -> Vec<ItemFile> {
        self.file_index
            .lock()
            .expect("file index mutex poisoned")
            .by_item
            .get(item_id)
            .cloned()
            .unwrap_or_default()
    }

    /// Rebuild the file index after a local write to `files` and tell
    /// consumers the owner's attachments changed. An owner that is not
    /// an item of this doc gets no event: nothing shows its files.
    fn files_changed(&self, item_id: &str) {
        self.rebuild_file_index();
        if self.find_item(item_id).is_ok() {
            self.push_event(AppEvent::ItemFilesChanged {
                id: item_id.to_string(),
                files: self.files_of(item_id),
            });
        }
    }

    fn order_list(&self, list_id: &str) -> LoroMovableList {
        self.inner
            .get_movable_list(order_root_name(list_id).as_str())
    }

    fn focus_list(&self) -> LoroMovableList {
        self.inner.get_movable_list(FOCUS_CONTAINER)
    }

    /// Raw encoded elements of the `focus` container in order. A
    /// non-string slot (never emitted) surfaces as an unparseable dead
    /// ref rather than aborting the read.
    fn focus_raw(&self) -> Vec<String> {
        let list = self.focus_list();
        (0..list.len())
            .map(|i| match list.get(i) {
                Some(ValueOrContainer::Value(v)) => v.into_string().ok().map(|s| s.to_string()),
                _ => None,
            })
            .map(|s| s.unwrap_or_default())
            .collect()
    }

    /// Classify the focus container against the item index. Locks the
    /// index once; a ref is a live *entry* iff it parses, is the first
    /// ref for its item id, and is either local to an item the index
    /// knows to be Open or foreign (which this doc cannot judge, so it
    /// is kept for the host). Everything else is dead garbage to sweep.
    fn scan_focus(&self) -> FocusScan {
        let raw = self.focus_raw();
        let guard = self.item_index.lock().expect("item index mutex poisoned");
        let mut seen: HashSet<String> = HashSet::new();
        let mut entries = Vec::new();
        let mut dead_idx = Vec::new();
        for (i, s) in raw.iter().enumerate() {
            let live = FocusRef::parse(s).filter(|r| {
                let resolvable =
                    !r.is_local() || guard.meta.get(&r.item_id).is_some_and(|m| m.open);
                resolvable && seen.insert(r.item_id.clone())
            });
            match live {
                Some(r) => entries.push(r),
                None => dead_idx.push(i),
            }
        }
        FocusScan {
            raw,
            entries,
            dead_idx,
        }
    }

    /// Delete, in one uncommitted batch, every focus ref whose item id is
    /// in `remove_items` — local or foreign form alike (item ids are
    /// globally unique, so the host prunes a closed foreign item by its
    /// id) — **plus** all dead refs (the folded sweep). Returns the
    /// number of slots removed; the caller commits.
    fn prune_focus_refs(&self, remove_items: &HashSet<String>) -> usize {
        let scan = self.scan_focus();
        let mut to_delete: Vec<usize> = scan.dead_idx.clone();
        for (i, s) in scan.raw.iter().enumerate() {
            if let Some(r) = FocusRef::parse(s)
                && remove_items.contains(&r.item_id)
            {
                to_delete.push(i);
            }
        }
        to_delete.sort_unstable();
        to_delete.dedup();
        if to_delete.is_empty() {
            return 0;
        }
        let focus = self.focus_list();
        let mut removed = 0;
        for &i in to_delete.iter().rev() {
            if focus.delete(i, 1).is_ok() {
                removed += 1;
            }
        }
        removed
    }

    /// Item container lookup, gated on the disposable index so a doc
    /// mid-boot-replay reports "not found" until `finish_oplog_replay`
    /// materializes state (deliberate: see the deferred-replay test).
    fn find_item(&self, item_id: &str) -> Result<LoroMap, DocError> {
        {
            let guard = self.item_index.lock().expect("item index mutex poisoned");
            if !guard.meta.contains_key(item_id) {
                return Err(DocError::ItemNotFound(item_id.to_string()));
            }
        }
        item_map_of(&self.items(), item_id)
            .ok_or_else(|| DocError::ItemNotFound(item_id.to_string()))
    }

    fn find_list(&self, list_id: &str) -> Result<(usize, LoroMap), DocError> {
        let lists = self.lists();
        for i in 0..lists.len() {
            if let Some(map) = list_map_at(&lists, i)
                && read_string(&map, KEY_ID).as_deref() == Some(list_id)
            {
                return Ok((i, map));
            }
        }
        Err(DocError::ListNotFound(list_id.into()))
    }

    fn visible_list_index(&self, list_id: &str) -> Option<usize> {
        self.all_lists().iter().position(|l| l.id == list_id)
    }

    /// Resolve an active-projection `target_index` for the active list
    /// `list_id` to the raw index in the `lists` container. The mover is
    /// removed from the sequence, the slot is found among the remaining
    /// **active** rows, and the mover lands immediately before the row
    /// at that active position (or right after the last active row when
    /// past-end) — so archived rows interspersed in the container never
    /// skew a drop position computed against the active-only nav.
    fn resolve_active_move_target(
        &self,
        list_id: &str,
        target_index: usize,
    ) -> Result<usize, DocError> {
        let lists = self.lists();
        // Active flag per remaining row (mover excluded), in raw order.
        // Unparseable rows, and rows repeating an earlier row's id (which
        // `all_lists` hides), count as occupied-but-inactive slots.
        let mut rest: Vec<bool> = Vec::new();
        let mut seen: HashSet<String> = HashSet::new();
        for i in 0..lists.len() {
            let Some(map) = list_map_at(&lists, i) else {
                rest.push(false);
                continue;
            };
            let id = read_string(&map, KEY_ID);
            if id.as_deref() == Some(list_id) {
                continue;
            }
            let first_for_id = id.is_some_and(|id| seen.insert(id));
            rest.push(first_for_id && read_i64(&map, KEY_ARCHIVED_AT).is_none());
        }
        let mut active_seen = 0usize;
        let mut after_last_active = 0usize;
        for (pos, active) in rest.iter().enumerate() {
            if *active {
                if active_seen == target_index {
                    return Ok(pos);
                }
                active_seen += 1;
                after_last_active = pos + 1;
            }
        }
        Ok(after_last_active)
    }

    fn assert_list_exists(&self, list_id: &str) -> Result<(), DocError> {
        if is_reserved_list(list_id) {
            return Ok(());
        }
        self.find_list(list_id).map(|_| ())
    }

    fn emit_item_diffs(&self, pre_items: &[ItemView]) {
        let post_items: Vec<ItemView> = self.iter_items().collect();
        let mut emitted = Vec::new();
        diff_items(pre_items, &post_items, &mut emitted);
        self.emit_notes_deltas_for(&emitted);
        for ev in emitted {
            self.push_event(ev);
        }
    }

    /// Move the capture cursor over what an import just brought in.
    ///
    /// Other peers' ops only ever arrive by import, so all of them in
    /// the oplog count as captured. Of this device's own, only those
    /// the blob declared (`own_end`: a device taking back ops it lost),
    /// and never past what the oplog holds: a blob whose ops are still
    /// waiting on a dependency has applied nothing yet, and a cursor
    /// ahead of the oplog would read as uncaptured local work.
    fn mark_imported(&mut self, own_end: Option<i32>) {
        let own = self.inner.peer_id();
        let oplog = self.inner.oplog_vv();
        let held = oplog.get(&own).copied().unwrap_or(0);
        let was = self.last_persisted_vv.get(&own).copied().unwrap_or(0);
        let now = was.max(own_end.unwrap_or(0).min(held)).min(held);
        self.last_persisted_vv = oplog;
        self.last_persisted_vv.insert(own, now);
    }

    fn import_remote_blob(
        &mut self,
        dek: &Dek,
        blob: &EncryptedBlob,
    ) -> Result<VersionVector, DocError> {
        let mut end = VersionVector::new();
        self.import_remote_blob_if(dek, blob, |range| {
            end = range.end.clone();
            true
        })?;
        Ok(end)
    }

    /// Decrypt a blob, read the range it declares, and import it only
    /// if `accept` says so. Returns whether it was imported.
    fn import_remote_blob_if(
        &mut self,
        dek: &Dek,
        blob: &EncryptedBlob,
        accept: impl FnOnce(&BlobRange) -> bool,
    ) -> Result<bool, DocError> {
        if blob.nonce.len() != AEAD_NONCE_LEN {
            return Err(DocError::Invalid(format!(
                "expected {AEAD_NONCE_LEN}-byte nonce, got {}",
                blob.nonce.len()
            )));
        }
        let plaintext = dek.open(&blob.ciphertext, &blob.nonce)?;
        // The blob's *declared* range, not `ImportStatus.success`: a
        // duplicate import is a no-op success-wise but still proves the
        // sender possesses those ops. Checksum already guaranteed by
        // the AEAD open above.
        let meta = LoroDoc::decode_import_blob_meta(&plaintext, false)
            .map_err(|e| DocError::Loro(e.to_string()))?;
        let range = BlobRange {
            snapshot: meta.mode.is_snapshot(),
            start: meta.partial_start_vv,
            end: meta.partial_end_vv,
        };
        if !accept(&range) {
            return Ok(false);
        }
        self.inner.import_with(&plaintext, "remote")?;
        self.mark_imported(range.end.get(&self.inner.peer_id()).copied());
        Ok(true)
    }

    fn emit_state_diff(
        &self,
        pre_items: &[ItemView],
        pre_lists: &[ListView],
        pre_settings: &SettingsView,
    ) {
        let post_items: Vec<ItemView> = self.iter_items().collect();
        let post_lists: Vec<ListView> = self.all_lists();
        let post_settings = self.get_settings();
        let mut emitted = Vec::new();
        diff_settings(pre_settings, &post_settings, &mut emitted);
        diff_lists(pre_lists, &post_lists, &mut emitted);
        diff_items(pre_items, &post_items, &mut emitted);
        self.emit_notes_deltas_for(&emitted);
        for ev in emitted {
            self.push_event(ev);
        }
    }
}

#[derive(Serialize, Deserialize)]
struct LocalState {
    version: u8,
    #[serde(with = "serde_bytes")]
    snapshot: Vec<u8>,
    #[serde(with = "serde_bytes")]
    last_persisted_vv: Vec<u8>,
}

/// An item's export form (`JsonExport.items`, and the payload of a
/// cross-doc move).
fn export_item(item: ItemView) -> ExportItem {
    ExportItem {
        id: item.id,
        text: item.text,
        notes: item.notes,
        list_id: item.list_id,
        lifecycle: ExportLifecycle {
            state: item.state.name().to_string(),
            at: item.lifecycle_at,
            from_state: item.from_state.map(|s| s.name().to_string()),
        },
        when: item.when_zoned.or(item.when),
        when_suggested: item.when_suggested,
        event: item.event,
        duration: item.duration,
        place: item.place,
        created_at: item.created_at,
        created_by: item.created_by,
        assignee: item.assignee,
        subtasks: item.subtasks,
        files: item
            .files
            .into_iter()
            .map(|f| ExportFile {
                id: f.id,
                name: f.name,
                mime: f.mime,
                size: f.size,
                key: None,
                created_at: None,
                created_by: None,
            })
            .collect(),
        started_at: item.started_at,
        done_at: item.done_at,
        binned_at: item.binned_at,
        inbox_at: item.inbox_at,
    }
}

/// Where a cross-doc move re-points the Focus entries of the moved
/// items (`spec/focus.md` "Foreign refs").
pub struct FocusRetarget<'a> {
    /// The account's Home doc, which holds Focus. May be the move's
    /// source or target.
    pub home: &'a Doc,
    /// The target doc's id, or `None` when the target is Home itself
    /// (the refs become local).
    pub target_doc_id: Option<&'a str>,
}

/// Move items from one doc to another (`spec/sharing-plan.md`
/// "Cross-doc move"): `dst` adopts them under their own ids at
/// `target_index` of `list_id`, Home's Focus entries follow, then `src`
/// releases them. There is no atomicity across docs, so the order is
/// the safe one: a failure or crash part-way leaves a duplicate, never
/// a loss. Each doc gets one commit (one undo step); undoing the move
/// means undoing all of them, which is the host's job. So are the
/// items' attachment blobs (`spec/attachments.md` "Cross-doc move"):
/// copied to `dst` on the server before this call. The release marks
/// `src`'s entries for purge, so their blobs go the ordinary way.
pub fn move_items_across_docs(
    src: &Doc,
    dst: &Doc,
    item_ids: &[&str],
    list_id: &str,
    target_index: usize,
    focus: Option<FocusRetarget<'_>>,
) -> Result<(), DocError> {
    let items = src.export_items(item_ids)?;
    dst.adopt_items(&items, list_id, target_index)?;
    if let Some(f) = focus {
        f.home.retarget_focus(item_ids, f.target_doc_id)?;
    }
    src.release_items(item_ids)
}

fn assert_unique_item_ids(item_ids: &[&str]) -> Result<(), DocError> {
    let mut seen = HashSet::with_capacity(item_ids.len());
    for item_id in item_ids {
        if !seen.insert(*item_id) {
            return Err(DocError::Invalid(format!("duplicate item id: {item_id}")));
        }
    }
    Ok(())
}

/// The reserved list ids: addressable by items, never a ListMeta row.
fn is_reserved_list(list_id: &str) -> bool {
    list_id == LIST_INBOX
}

fn seed_builtins(doc: &LoroDoc) -> Result<bool, DocError> {
    // The reserved lists have no ListMeta row, and Inbox no container
    // at all (its items carry no location). Touch the root containers so fresh docs keep the
    // same top-level shape; no ops are emitted for untouched roots.
    //
    // Starter content (`WELCOME_ITEM`) is deliberately NOT seeded
    // here: genesis must stay a clean empty baseline so a second replica
    // constructed the same way doesn't mint a duplicate. The
    // account-creating *client* calls `Doc::seed_welcome` right after
    // create (the web runtime / the CLI `bootstrap::welcome_doc`);
    // other devices receive it through sync.
    let _ = doc.get_map(ROOT_ITEMS);
    let _ = doc.get_movable_list(ROOT_LISTS);
    let _ = doc.get_map(ROOT_SETTINGS);
    Ok(false)
}

fn item_map_of(items: &LoroMap, item_id: &str) -> Option<LoroMap> {
    match items.get(item_id)? {
        ValueOrContainer::Container(Container::Map(m)) => Some(m),
        _ => None,
    }
}

fn list_map_at(lists: &LoroMovableList, idx: usize) -> Option<LoroMap> {
    match lists.get(idx)? {
        ValueOrContainer::Container(Container::Map(m)) => Some(m),
        _ => None,
    }
}

fn scalar_entry_at(order: &LoroMovableList, idx: usize) -> Option<OrderEntry> {
    match order.get(idx)? {
        ValueOrContainer::Value(v) => v
            .into_string()
            .ok()
            .and_then(|s| OrderEntry::parse(s.as_ref())),
        _ => None,
    }
}

fn read_string(map: &LoroMap, key: &str) -> Option<String> {
    let v = map.get(key)?;
    let value = v.as_value()?.clone();
    value.into_string().ok().map(|s| s.to_string())
}

/// Read a text container's content. Anything other than a text container
/// at the key yields `None`, like an absent key.
fn read_text(map: &LoroMap, key: &str) -> Option<String> {
    match map.get(key)? {
        ValueOrContainer::Container(Container::Text(t)) => Some(t.to_string()),
        _ => None,
    }
}

/// Check a UTF-16 delta against the text it will be applied to: every
/// retain / delete stays within the text and every position it lands on
/// is a scalar boundary (never inside a surrogate pair). Inserts are
/// only counted. Nothing is written here, so a bad delta is rejected
/// whole rather than half-applied.
fn validate_utf16_delta(current: &str, delta: &[NotesDeltaOp]) -> Result<(), DocError> {
    // UTF-16 offsets that begin a scalar, plus the end offset.
    let mut boundaries = HashSet::new();
    let mut total = 0usize;
    for c in current.chars() {
        boundaries.insert(total);
        total += c.len_utf16();
    }
    boundaries.insert(total);
    let bad = |what: &str| DocError::Invalid(format!("notes delta: {what}"));
    let mut pos = 0usize;
    for op in delta {
        match op {
            NotesDeltaOp::Retain { retain } => {
                pos = pos.checked_add(*retain).ok_or_else(|| bad("overflow"))?;
                if pos > total {
                    return Err(bad("retain past end"));
                }
            }
            NotesDeltaOp::Delete { delete } => {
                let end = pos.checked_add(*delete).ok_or_else(|| bad("overflow"))?;
                if end > total {
                    return Err(bad("delete past end"));
                }
                if !boundaries.contains(&pos) || !boundaries.contains(&end) {
                    return Err(bad("delete splits a surrogate pair"));
                }
                // The text shrinks, but so does every later offset; keep
                // validating against the original coordinates by
                // shifting the boundary set is overkill for short notes:
                // rebuild the remaining boundaries instead.
                let removed = end - pos;
                boundaries = boundaries
                    .into_iter()
                    .filter(|b| *b < pos || *b >= end)
                    .map(|b| if b >= end { b - removed } else { b })
                    .collect();
                total -= removed;
            }
            NotesDeltaOp::Insert { insert } => {
                if !boundaries.contains(&pos) {
                    return Err(bad("insert splits a surrogate pair"));
                }
                let len = insert.encode_utf16().count();
                boundaries = boundaries
                    .into_iter()
                    .map(|b| if b >= pos { b + len } else { b })
                    .collect();
                let mut off = pos;
                for c in insert.chars() {
                    boundaries.insert(off);
                    off += c.len_utf16();
                }
                total += len;
                pos += len;
            }
        }
    }
    Ok(())
}

/// Convert a Loro text delta (Unicode-scalar units) into UTF-16 units
/// against `pre`, the text before the change. Returns the converted
/// delta and the text after the change, or `None` when the delta does
/// not fit `pre` (the shadow was out of step). Attributes are dropped:
/// Phase 2 is plain text.
fn utf16_delta_from_scalar(pre: &str, delta: &[TextDelta]) -> Option<(Vec<NotesDeltaOp>, String)> {
    let chars: Vec<char> = pre.chars().collect();
    let mut cursor = 0usize;
    let mut out = Vec::with_capacity(delta.len());
    let mut post = String::with_capacity(pre.len());
    for op in delta {
        match op {
            TextDelta::Retain { retain, .. } => {
                let end = cursor.checked_add(*retain)?;
                let slice = chars.get(cursor..end)?;
                let n: usize = slice.iter().map(|c| c.len_utf16()).sum();
                post.extend(slice);
                out.push(NotesDeltaOp::Retain { retain: n });
                cursor = end;
            }
            TextDelta::Delete { delete } => {
                let end = cursor.checked_add(*delete)?;
                let slice = chars.get(cursor..end)?;
                let n: usize = slice.iter().map(|c| c.len_utf16()).sum();
                out.push(NotesDeltaOp::Delete { delete: n });
                cursor = end;
            }
            TextDelta::Insert { insert, .. } => {
                post.push_str(insert);
                out.push(NotesDeltaOp::Insert {
                    insert: insert.clone(),
                });
            }
        }
    }
    post.extend(chars.get(cursor..)?);
    Some((out, post))
}

/// Full-replace delta from `pre` to `post` (UTF-16 units): delete
/// everything, insert the new text. Empty when they are equal.
fn replace_delta(pre: &str, post: &str) -> Vec<NotesDeltaOp> {
    if pre == post {
        return Vec::new();
    }
    let mut out = Vec::with_capacity(2);
    let len = pre.encode_utf16().count();
    if len > 0 {
        out.push(NotesDeltaOp::Delete { delete: len });
    }
    if !post.is_empty() {
        out.push(NotesDeltaOp::Insert {
            insert: post.to_string(),
        });
    }
    out
}

/// Compose two UTF-16 deltas so that `compose(a, b)` applied to a text
/// equals applying `a` then `b`. Standard Quill compose over plain
/// text (no attributes). Trailing retains are trimmed.
fn compose_utf16_deltas(a: &[NotesDeltaOp], b: &[NotesDeltaOp]) -> Vec<NotesDeltaOp> {
    if a.is_empty() {
        return trim_delta(b.to_vec());
    }
    if b.is_empty() {
        return trim_delta(a.to_vec());
    }
    // Expand `a` into a per-unit stream is wasteful; instead iterate
    // both with remaining counts.
    #[derive(Clone)]
    enum Cur {
        Retain(usize),
        Insert(Vec<u16>),
        Delete(usize),
    }
    let to_cur = |op: &NotesDeltaOp| match op {
        NotesDeltaOp::Retain { retain } => Cur::Retain(*retain),
        NotesDeltaOp::Insert { insert } => Cur::Insert(insert.encode_utf16().collect()),
        NotesDeltaOp::Delete { delete } => Cur::Delete(*delete),
    };
    let mut ai = a.iter().map(to_cur).peekable();
    let mut bi = b.iter().map(to_cur).peekable();
    let mut out: Vec<Cur> = Vec::new();
    let push = |out: &mut Vec<Cur>, c: Cur| match (out.last_mut(), c) {
        (Some(Cur::Retain(x)), Cur::Retain(y)) => *x += y,
        (Some(Cur::Delete(x)), Cur::Delete(y)) => *x += y,
        (Some(Cur::Insert(x)), Cur::Insert(y)) => x.extend(y),
        (_, c) => out.push(c),
    };
    let mut a_cur: Option<Cur> = ai.next();
    let mut b_cur: Option<Cur> = bi.next();
    loop {
        match (a_cur.take(), b_cur.take()) {
            (None, None) => break,
            (Some(x), None) => {
                push(&mut out, x);
                a_cur = ai.next();
            }
            (None, Some(y)) => {
                push(&mut out, y);
                b_cur = bi.next();
            }
            (Some(Cur::Delete(n)), y) => {
                // Deletes in `a` pass through untouched.
                push(&mut out, Cur::Delete(n));
                a_cur = ai.next();
                b_cur = y;
            }
            (x, Some(Cur::Insert(s))) => {
                // Inserts in `b` pass through untouched.
                push(&mut out, Cur::Insert(s));
                b_cur = bi.next();
                a_cur = x;
            }
            (Some(Cur::Retain(n)), Some(Cur::Retain(m))) => {
                let k = n.min(m);
                push(&mut out, Cur::Retain(k));
                a_cur = (n > k).then_some(Cur::Retain(n - k)).or_else(|| ai.next());
                b_cur = (m > k).then_some(Cur::Retain(m - k)).or_else(|| bi.next());
            }
            (Some(Cur::Retain(n)), Some(Cur::Delete(m))) => {
                let k = n.min(m);
                push(&mut out, Cur::Delete(k));
                a_cur = (n > k).then_some(Cur::Retain(n - k)).or_else(|| ai.next());
                b_cur = (m > k).then_some(Cur::Delete(m - k)).or_else(|| bi.next());
            }
            (Some(Cur::Insert(s)), Some(Cur::Retain(m))) => {
                let k = s.len().min(m);
                push(&mut out, Cur::Insert(s[..k].to_vec()));
                a_cur = (s.len() > k)
                    .then(|| Cur::Insert(s[k..].to_vec()))
                    .or_else(|| ai.next());
                b_cur = (m > k).then_some(Cur::Retain(m - k)).or_else(|| bi.next());
            }
            (Some(Cur::Insert(s)), Some(Cur::Delete(m))) => {
                // `b` deletes what `a` inserted: they cancel.
                let k = s.len().min(m);
                a_cur = (s.len() > k)
                    .then(|| Cur::Insert(s[k..].to_vec()))
                    .or_else(|| ai.next());
                b_cur = (m > k).then_some(Cur::Delete(m - k)).or_else(|| bi.next());
            }
        }
    }
    let ops = out
        .into_iter()
        .map(|c| match c {
            Cur::Retain(n) => NotesDeltaOp::Retain { retain: n },
            Cur::Delete(n) => NotesDeltaOp::Delete { delete: n },
            Cur::Insert(u) => NotesDeltaOp::Insert {
                insert: String::from_utf16_lossy(&u),
            },
        })
        .collect();
    trim_delta(ops)
}

fn trim_delta(mut ops: Vec<NotesDeltaOp>) -> Vec<NotesDeltaOp> {
    while matches!(ops.last(), Some(NotesDeltaOp::Retain { .. })) {
        ops.pop();
    }
    ops
}

/// `duration` register as minutes; an out-of-range value (a newer client
/// with a wider bound, or a stray write) reads as unset.
fn read_duration(map: &LoroMap) -> Option<u32> {
    let n = read_i64(map, KEY_DURATION)?;
    u32::try_from(n)
        .ok()
        .filter(|n| (1..=MAX_DURATION_MINUTES).contains(n))
}

/// `place` register; anything that is not a well-formed place map (a
/// stray write, a newer shape) reads as unset.
fn read_place(map: &LoroMap) -> Option<Place> {
    let v = map.get(KEY_PLACE)?;
    Place::from_loro_value(v.as_value()?)
}

/// The raw `subtasks` list paired with its well-formed nodes, each with
/// its index in the raw list. A malformed node, or a second node with
/// an id already seen, is skipped (it stays in the list, unread).
fn subtask_nodes(map: &LoroMap) -> Option<(LoroMovableList, SubtaskNodes)> {
    let ValueOrContainer::Container(Container::MovableList(list)) = map.get(KEY_SUBTASKS)? else {
        return None;
    };
    let mut seen = HashSet::new();
    let mut nodes = Vec::new();
    for i in 0..list.len() {
        let Some(ValueOrContainer::Value(v)) = list.get(i) else {
            continue;
        };
        if let Some(sub) = Subtask::from_loro_value(&v)
            && seen.insert(sub.id.clone())
        {
            nodes.push((i, sub));
        }
    }
    Some((list, nodes))
}

/// An item's subtasks in order; none when the list was never created.
fn read_subtasks(map: &LoroMap) -> Vec<Subtask> {
    subtask_nodes(map)
        .map(|(_, nodes)| nodes.into_iter().map(|(_, s)| s).collect())
        .unwrap_or_default()
}

fn read_i64(map: &LoroMap, key: &str) -> Option<i64> {
    let v = map.get(key)?;
    let value = v.as_value()?.clone();
    value.into_i64().ok()
}

fn settings_view(map: &LoroMap) -> SettingsView {
    SettingsView {
        // Inbox has no ListMeta row, so its saved default view lives
        // here; same encoding and same absent ≡ no-default reading as a
        // user list's `view` key.
        inbox_view: read_default_view(map, KEY_INBOX_VIEW),
        doc_name: read_string(map, KEY_DOC_NAME)
            .map(|n| n.trim().to_string())
            .filter(|n| !n.is_empty()),
        calendar_hidden_docs: read_string_list(map, KEY_CALENDAR_HIDDEN_DOCS),
    }
}

/// Read a plain list-of-strings value. Absent, the wrong shape, or
/// non-string members all read as empty / skipped — the caller treats
/// the result as a set (deduped here, first occurrence wins).
fn read_string_list(map: &LoroMap, key: &str) -> Vec<String> {
    let Some(v) = map.get(key) else {
        return Vec::new();
    };
    let Some(value) = v.as_value() else {
        return Vec::new();
    };
    let Ok(list) = value.clone().into_list() else {
        return Vec::new();
    };
    let mut out: Vec<String> = Vec::with_capacity(list.len());
    for member in list.iter() {
        if let Ok(s) = member.clone().into_string() {
            let s = s.to_string();
            if !s.is_empty() && !out.contains(&s) {
                out.push(s);
            }
        }
    }
    out
}

/// Location/lifecycle slice used by the projection index. Items with a
/// missing or unparseable `location` deterministically project into
/// `inbox` so data is never hidden by a bad register. `list_id` is
/// `located_in` here; [`ProjectionIndex::resolve`] folds orphans into
/// Inbox.
fn item_meta(map: &LoroMap) -> ItemMeta {
    let (list_id, placement_id) = read_string(map, KEY_LOCATION)
        .and_then(|s| Location::parse(&s))
        .map(|l| (l.list_id, l.placement_id))
        .unwrap_or_else(|| (LIST_INBOX.to_string(), String::new()));
    ItemMeta {
        located_in: list_id.clone(),
        list_id,
        placement_id,
        open: is_open(map),
        event: is_event(map),
        dated: is_dated(map),
        created_at: read_i64(map, KEY_CREATED_AT).unwrap_or(0),
        inbox_at: read_i64(map, KEY_INBOX_AT),
    }
}

/// Validate a calendar date and return it normalized. Accepts
/// exactly `YYYY-MM-DD` (4-digit year, 2-digit month, 2-digit day) that
/// names a real calendar day (month 1–12, day within the month's length,
/// leap years honored). Leading/trailing whitespace is trimmed before
/// checking. Any other shape — a time component, unix millis, a
/// single-digit field, an out-of-range day — is rejected. The value is a
/// floating local date; no timezone is applied.
fn parse_date(raw: &str) -> Result<String, DocError> {
    let s = raw.trim();
    let bytes = s.as_bytes();
    let invalid = || DocError::Invalid(format!("date must be YYYY-MM-DD: {raw:?}"));
    if bytes.len() != 10 || bytes[4] != b'-' || bytes[7] != b'-' {
        return Err(invalid());
    }
    let digits = |from: usize, to: usize| -> Option<u32> {
        let part = &s[from..to];
        if part.bytes().all(|b| b.is_ascii_digit()) {
            part.parse::<u32>().ok()
        } else {
            None
        }
    };
    let (year, month, day) = match (digits(0, 4), digits(5, 7), digits(8, 10)) {
        (Some(y), Some(m), Some(d)) => (y, m, d),
        _ => return Err(invalid()),
    };
    if !(1..=12).contains(&month) || day < 1 {
        return Err(invalid());
    }
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let days_in_month = match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if leap => 29,
        2 => 28,
        _ => unreachable!(),
    };
    if day > days_in_month {
        return Err(invalid());
    }
    Ok(s.to_string())
}

/// Whether a normalised `when` carries a time part (`YYYY-MM-DDTHH:MM`,
/// 16 chars, with or without a `[Zone]` suffix) rather than being
/// all-day (10 chars).
fn when_is_timed(normalized: &str) -> bool {
    normalized.len() >= 16
}

/// Validate a planned date and return it normalized (trimmed). Accepts
/// `YYYY-MM-DD` (all-day, 10 chars), `YYYY-MM-DDTHH:MM` (timed, 16
/// chars, hour `00..=23`, minute `00..=59`), both floating, and a timed
/// value fixed to a zone, `YYYY-MM-DDTHH:MM[Zone]` (RFC 9557 with an
/// IANA id, `spec/calendar-plan.md` "Fixed instants"). The date part
/// goes through `parse_date`'s calendar check. Seconds, offsets and
/// a zone on an all-day value are rejected. The zone is checked by
/// shape only and kept as written: whether this device's tzdb knows it
/// is the writer's question (`Doc::set_item_when`), not the grammar's,
/// so an import from a device with newer tzdata keeps its value.
fn parse_when(raw: &str) -> Result<String, DocError> {
    let s = raw.trim();
    let invalid = || {
        DocError::Invalid(format!(
            "when must be YYYY-MM-DD, YYYY-MM-DDTHH:MM or YYYY-MM-DDTHH:MM[Zone]: {raw:?}"
        ))
    };
    let (wall, zone) = zone::split(s);
    if zone.is_some_and(|z| !zone::is_well_formed(z)) {
        return Err(invalid());
    }
    match wall.len() {
        10 => parse_date(wall)
            .map(|_| s.to_string())
            .map_err(|_| invalid()),
        16 => {
            let bytes = wall.as_bytes();
            if bytes[10] != b'T' || bytes[13] != b':' {
                return Err(invalid());
            }
            parse_date(&wall[..10]).map_err(|_| invalid())?;
            let two = |from: usize| -> Option<u32> {
                let part = &wall[from..from + 2];
                if part.bytes().all(|b| b.is_ascii_digit()) {
                    part.parse::<u32>().ok()
                } else {
                    None
                }
            };
            match (two(11), two(14)) {
                (Some(h), Some(m)) if h <= 23 && m <= 59 => Ok(s.to_string()),
                _ => Err(invalid()),
            }
        }
        _ => Err(invalid()),
    }
}

/// The zone id of a fixed `when` register value ([`ItemView::when_zoned`]).
fn zone_of(when_zoned: &Option<String>) -> Option<String> {
    when_zoned
        .as_deref()
        .and_then(|w| zone::split(w).1)
        .map(str::to_string)
}

/// `parse_when` for a value that must stay floating (a suggestion).
fn parse_floating_when(raw: &str) -> Result<String, DocError> {
    let value = parse_when(raw)?;
    if zone::split(&value).1.is_some() {
        return Err(DocError::Invalid(format!(
            "a suggested when takes no zone: {raw:?}"
        )));
    }
    Ok(value)
}

fn item_view(map: &LoroMap) -> Option<ItemView> {
    let location = read_string(map, KEY_LOCATION)
        .and_then(|s| Location::parse(&s))
        .map(|l| l.list_id)
        .unwrap_or_else(|| LIST_INBOX.to_string());
    let (state, lifecycle_at, from_state) = workflow_register(map);
    let stored_when = read_string(map, KEY_WHEN).filter(|s| !s.is_empty());
    Some(ItemView {
        id: read_string(map, KEY_ID)?,
        text: read_string(map, KEY_TEXT)?,
        notes: read_text(map, KEY_NOTES).unwrap_or_default(),
        list_id: location,
        state,
        lifecycle_at,
        from_state,
        when: stored_when.as_deref().map(zone::localize),
        when_zoned: stored_when.filter(|s| zone::split(s).1.is_some()),
        when_suggested: read_string(map, KEY_WHEN_SUGGESTED).filter(|s| !s.is_empty()),
        event: is_event(map),
        duration: read_duration(map),
        place: read_place(map),
        created_at: read_i64(map, KEY_CREATED_AT)?,
        created_by: read_string(map, KEY_CREATED_BY).filter(|s| !s.is_empty()),
        assignee: read_string(map, KEY_ASSIGNEE).filter(|s| !s.is_empty()),
        subtasks: read_subtasks(map),
        // Filled by `Doc::resolved_view`: the entries are not in the map.
        files: Vec::new(),
        started_at: read_i64(map, KEY_STARTED_AT),
        done_at: read_i64(map, KEY_DONE_AT),
        binned_at: read_i64(map, KEY_BINNED_AT),
        inbox_at: read_i64(map, KEY_INBOX_AT),
    })
}

fn list_view(map: &LoroMap) -> Option<ListView> {
    Some(ListView {
        id: read_string(map, KEY_ID)?,
        name: read_string(map, KEY_NAME)?,
        icon: read_string(map, KEY_ICON).filter(|s| !s.is_empty()),
        default_view: read_default_view(map, KEY_VIEW),
        archived_at: read_i64(map, KEY_ARCHIVED_AT),
        created_at: read_i64(map, KEY_CREATED_AT)?,
        // Resolved over every row by `all_lists`, never from one row.
        parent: None,
    })
}

/// The sidebar projection of nested lists (`spec/nested-lists-plan.md`
/// "Projection", the contract). `rows` is one entry per list, the first
/// ListMeta row for each id (`all_lists`' duplicate rule), in any order:
/// `(id, the parent register as written, archived)`. Returns each row's
/// resolved parent, index for index.
///
/// X is shown under P exactly when X's register names P, P ≠ X, P has a
/// row and is not archived (X's parent *resolves*), and P's own parent
/// does not resolve. Rule 3 reads one step only, so nothing recursive is
/// walked: a dangling parent, every row of a cycle and the deeper row of
/// a depth-2 chain all land at top level, the same on every replica.
pub fn resolve_list_parents(rows: &[(&str, Option<&str>, bool)]) -> Vec<Option<String>> {
    let archived: HashMap<&str, bool> = rows.iter().map(|&(id, _, a)| (id, a)).collect();
    let raw: HashMap<&str, Option<&str>> = rows.iter().map(|&(id, p, _)| (id, p)).collect();
    let resolves = |id: &str, p: Option<&str>| -> bool {
        p.is_some_and(|p| p != id && archived.get(p) == Some(&false))
    };
    rows.iter()
        .map(|&(id, p, _)| {
            let p = p.filter(|p| resolves(id, Some(p)))?;
            let grand = raw.get(p).copied().flatten();
            (!resolves(p, grand)).then(|| p.to_string())
        })
        .collect()
}

/// Read an encoded [`DefaultView`] register. Absent, empty, or written
/// by a future client in a form this build doesn't recognize all read as
/// `None` — "no saved default", so the client falls back to its own.
fn read_default_view(map: &LoroMap, key: &str) -> Option<DefaultView> {
    read_string(map, key)
        .as_deref()
        .and_then(DefaultView::parse)
}

/// Decode the item's workflow register: a plain `LoroValue` list
/// `[state, at]` or `[state, at, from_state]`. Wrong shape, non-integer
/// `state` / `at`, or an unrecognized state code (a newer client's
/// state) all read as `None` — the caller applies the
/// `[Backlog, created_at]` fallback so a future state degrades to
/// visible-and-open, never silently hidden. A `from_state` that is not
/// one this build can return to reads as absent and leaves the rest of
/// the register standing.
fn read_workflow(map: &LoroMap) -> Option<(WorkflowState, i64, Option<WorkflowState>)> {
    let v = map.get(KEY_LIFECYCLE)?;
    let value = v.as_value()?.clone();
    let list = value.into_list().ok()?;
    let (state, at, from) = match list.as_slice() {
        [state, at] => (state, at, None),
        [state, at, from] => (state, at, Some(from)),
        _ => return None,
    };
    let state = WorkflowState::from_code(state.clone().into_i64().ok()?)?;
    let at = at.clone().into_i64().ok()?;
    let from = from
        .and_then(|f| f.clone().into_i64().ok())
        .and_then(WorkflowState::from_code);
    Some((state, at, kept_from_state(state, from)))
}

/// The `from_state` worth keeping beside `state`: only a closed item has
/// one, and only an open lane other than Backlog is recorded (Backlog is
/// where un-done lands without it).
fn kept_from_state(state: WorkflowState, from: Option<WorkflowState>) -> Option<WorkflowState> {
    from.filter(|f| state.is_closed() && f.is_open() && *f != WorkflowState::Backlog)
}

/// The item's whole workflow register, `(state, at, from_state)`, with
/// the absent/unparseable fallback applied: `[Backlog, created_at]`.
fn workflow_register(map: &LoroMap) -> (WorkflowState, i64, Option<WorkflowState>) {
    read_workflow(map).unwrap_or_else(|| {
        (
            WorkflowState::Backlog,
            read_i64(map, KEY_CREATED_AT).unwrap_or(0),
            None,
        )
    })
}

/// The register's `(state, at)`, fallback applied.
fn workflow_of(map: &LoroMap) -> (WorkflowState, i64) {
    let (state, at, _) = workflow_register(map);
    (state, at)
}

/// Write the workflow register as one atomic plain value — a single op,
/// merged whole by LWW. `from_state` is written only where it is kept
/// ([`kept_from_state`]), so every other register stays `[state, at]`.
fn write_workflow(
    map: &LoroMap,
    state: WorkflowState,
    at: i64,
    from_state: Option<WorkflowState>,
) -> Result<(), DocError> {
    let mut members = vec![LoroValue::I64(state.code()), LoroValue::I64(at)];
    if let Some(from) = kept_from_state(state, from_state) {
        members.push(LoroValue::I64(from.code()));
    }
    map.insert(KEY_LIFECYCLE, LoroValue::List(members.into()))?;
    Ok(())
}

/// One entry in the lifecycle-mutation vocabulary — the target of
/// [`Doc::set_items_lifecycle_impl`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LifecycleWrite {
    /// The transition table's targets (`spec/data-model.md` "Set
    /// lifecycle").
    Set(ItemLifecycle),
    /// Restore from the bin: clear `binned_at` only, revealing the
    /// preserved workflow state. No-op when not binned.
    Restore,
    /// Un-done: write the register's `from_state` (the open lane the
    /// item was closed from), or Backlog when it has none, but only for
    /// items currently resolved closed — Done or Cancelled (skips the
    /// rest, so a bulk un-done never disturbs open items).
    UnDone,
}

/// Apply one lifecycle transition to an item map per the transition
/// table (`spec/data-model.md` "Set lifecycle"). Returns whether
/// anything was written; does not commit. Re-applying the current
/// resolved lifecycle is a no-op.
///
/// - Open / Done / Cancelled targets write the register `[state, now]`
///   (a closed target adds the open lane left, `from_state`),
///   clear the bin mask, and ride the reflection stamps in the same
///   batch: entering In Progress sets `started_at` iff absent; entering
///   Done sets `done_at`. Cancelled stamps nothing — it is not a
///   completion, and throughput analytics must not count it as one.
/// - Binned sets the mask only — the register is preserved for restore.
fn apply_lifecycle(map: &LoroMap, lifecycle: ItemLifecycle, now: i64) -> Result<bool, DocError> {
    let binned = read_i64(map, KEY_BINNED_AT).is_some();
    match lifecycle.workflow_state() {
        None => {
            if binned {
                return Ok(false);
            }
            map.insert(KEY_BINNED_AT, now)?;
            Ok(true)
        }
        Some(want) => {
            let (cur, _, cur_from) = workflow_register(map);
            if !binned && cur == want {
                return Ok(false);
            }
            if binned {
                let _ = map.delete(KEY_BINNED_AT);
            }
            // Closing records the open lane being left, for un-done; a
            // closed item changing closed state (Done to Cancelled or
            // back) keeps the one it has.
            let from_state = if cur.is_open() { Some(cur) } else { cur_from };
            write_workflow(map, want, now, from_state)?;
            if want == WorkflowState::InProgress && read_i64(map, KEY_STARTED_AT).is_none() {
                map.insert(KEY_STARTED_AT, now)?;
            }
            if want == WorkflowState::Done {
                map.insert(KEY_DONE_AT, now)?;
            }
            Ok(true)
        }
    }
}

/// Dispatch a [`LifecycleWrite`] onto an item map. Returns whether
/// anything was written; does not commit.
fn apply_lifecycle_write(map: &LoroMap, write: LifecycleWrite, now: i64) -> Result<bool, DocError> {
    match write {
        LifecycleWrite::Set(lifecycle) => apply_lifecycle(map, lifecycle, now),
        LifecycleWrite::Restore => {
            if read_i64(map, KEY_BINNED_AT).is_none() {
                return Ok(false);
            }
            let _ = map.delete(KEY_BINNED_AT);
            Ok(true)
        }
        LifecycleWrite::UnDone => {
            let binned = read_i64(map, KEY_BINNED_AT).is_some();
            let (cur, _, from_state) = workflow_register(map);
            if binned || !cur.is_closed() {
                return Ok(false);
            }
            let back_to = from_state.unwrap_or(WorkflowState::Backlog);
            apply_lifecycle(map, back_to.into(), now)
        }
    }
}

fn is_open(map: &LoroMap) -> bool {
    read_i64(map, KEY_BINNED_AT).is_none() && workflow_of(map).0.is_open()
}

/// The item carries the event flag: the `event` register is `true`.
fn event_flag(map: &LoroMap) -> bool {
    map.get(KEY_EVENT)
        .and_then(|v| v.as_value().cloned())
        .and_then(|v| v.into_bool().ok())
        .unwrap_or(false)
}

/// The item has a `when`.
fn is_dated(map: &LoroMap) -> bool {
    read_string(map, KEY_WHEN).is_some_and(|s| !s.is_empty())
}

/// The item's span runs past one day: an all-day `when` covering two
/// days or more, or a timed one lasting 24 hours or more. A timed span
/// under 24 hours that crosses midnight is one sitting and does not
/// count. Read off `when` and `duration`, never stored.
fn spans_days(map: &LoroMap) -> bool {
    let Some(when) = read_string(map, KEY_WHEN).filter(|s| !s.is_empty()) else {
        return false;
    };
    let Some(minutes) = read_duration(map) else {
        return false;
    };
    if when_is_timed(&when) {
        minutes >= DAY_MINUTES
    } else {
        minutes > DAY_MINUTES
    }
}

/// The item is an event: dated, and either flagged or spanning days
/// (`spans_days`: a multi-day item cannot be a task, since ticking it
/// on one of its days would tick all of them). The one definition
/// behind `ItemView::event` and the projection. Derived, so no
/// concurrent edit of `event`, `when` and `duration` can leave a
/// multi-day task behind.
fn is_event(map: &LoroMap) -> bool {
    is_dated(map) && (event_flag(map) || spans_days(map))
}

fn hash_str(hasher: &mut Sha256, s: &str) {
    hasher.update((s.len() as u32).to_be_bytes());
    hasher.update(s.as_bytes());
}

fn hash_opt_str(hasher: &mut Sha256, v: Option<&str>) {
    match v {
        Some(s) => {
            hasher.update([1u8]);
            hash_str(hasher, s);
        }
        None => hasher.update([0u8]),
    }
}

fn hash_opt_place(hasher: &mut Sha256, v: Option<&Place>) {
    match v {
        Some(p) => {
            hasher.update([1u8]);
            hash_str(hasher, &p.label);
            hash_opt_i64(hasher, p.lat.map(f64::to_bits).map(|b| b as i64));
            hash_opt_i64(hasher, p.lon.map(f64::to_bits).map(|b| b as i64));
            hash_opt_str(hasher, p.address.as_deref());
            hash_opt_str(hasher, p.reference.as_deref());
        }
        None => hasher.update([0u8]),
    }
}

fn hash_opt_i64(hasher: &mut Sha256, v: Option<i64>) {
    match v {
        Some(n) => {
            hasher.update([1u8]);
            hasher.update(n.to_be_bytes());
        }
        None => hasher.update([0u8]),
    }
}

#[cfg(not(target_arch = "wasm32"))]
fn now_millis() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

#[cfg(target_arch = "wasm32")]
fn now_millis() -> i64 {
    js_sys::Date::now() as i64
}

fn new_id() -> String {
    Uuid::now_v7().simple().to_string()
}

/// Whether `s` is an id this doc would have minted itself: 32 lowercase
/// hex chars (`Uuid::simple`), the grammar `spec/data-model.md` reserves
/// for list / item ids. The reserved literals are *not* well-formed by
/// this test — callers that accept them check for them first. Used by
/// `import_json` to decide whether an exported id may be preserved.
fn is_well_formed_id(s: &str) -> bool {
    s.len() == 32
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Diff two ordered slices of `ItemView` by id and emit `AppEvent`s for
/// the transitions a UI store needs to mirror. Both slices are in the
/// canonical grouped walk order (`all_items`), so walking `post` with a
/// per-list counter reproduces each list's open projection. Used by
/// bulk local mutations and `import_json`, where the cheapest path to
/// per-id deltas is "snapshot before, snapshot after, walk both once."
fn diff_items(pre: &[ItemView], post: &[ItemView], out: &mut Vec<AppEvent>) {
    let pre_by_id: HashMap<&str, (usize, &ItemView)> = pre
        .iter()
        .enumerate()
        .map(|(i, it)| (it.id.as_str(), (i, it)))
        .collect();
    let post_by_id: HashMap<&str, (usize, &ItemView)> = post
        .iter()
        .enumerate()
        .map(|(i, it)| (it.id.as_str(), (i, it)))
        .collect();
    // Post-state open position per item id. Events emitted below are in
    // ascending post order, so a consumer applying
    // remove-then-insert-at-open_index per event converges on exactly
    // this projection.
    let mut open_counters = HashMap::<&str, usize>::new();
    let mut open_pos = HashMap::<&str, usize>::with_capacity(post.len());
    for it in post {
        if it.is_listed() {
            let counter = open_counters.entry(it.list_id.as_str()).or_insert(0);
            open_pos.insert(it.id.as_str(), *counter);
            *counter += 1;
        }
    }

    for it in pre {
        if !post_by_id.contains_key(it.id.as_str()) {
            out.push(AppEvent::ItemRemoved { id: it.id.clone() });
        }
    }
    for (post_idx, post_it) in post.iter().enumerate() {
        let open_index = open_pos.get(post_it.id.as_str()).copied();
        match pre_by_id.get(post_it.id.as_str()) {
            None => {
                out.push(AppEvent::ItemAdded {
                    id: post_it.id.clone(),
                    list_id: post_it.list_id.clone(),
                    text: post_it.text.clone(),
                    notes: post_it.notes.clone(),
                    created_at: post_it.created_at,
                    created_by: post_it.created_by.clone(),
                    assignee: post_it.assignee.clone(),
                    subtasks: post_it.subtasks.clone(),
                    files: post_it.files.clone(),
                    state: post_it.state,
                    lifecycle_at: post_it.lifecycle_at,
                    started_at: post_it.started_at,
                    done_at: post_it.done_at,
                    binned_at: post_it.binned_at,
                    when_zone: zone_of(&post_it.when_zoned),
                    when: post_it.when.clone(),
                    when_suggested: post_it.when_suggested.clone(),
                    event: post_it.event,
                    duration: post_it.duration,
                    place: post_it.place.clone(),
                    open_index,
                });
            }
            Some(&(pre_idx, pre_it)) => {
                if pre_it.text != post_it.text {
                    out.push(AppEvent::ItemTextChanged {
                        id: post_it.id.clone(),
                        text: post_it.text.clone(),
                    });
                }
                if pre_it.notes != post_it.notes {
                    out.push(AppEvent::ItemNotesChanged {
                        id: post_it.id.clone(),
                        notes: post_it.notes.clone(),
                    });
                }
                if pre_it.assignee != post_it.assignee {
                    out.push(AppEvent::ItemAssigneeChanged {
                        id: post_it.id.clone(),
                        assignee: post_it.assignee.clone(),
                    });
                }
                if pre_it.subtasks != post_it.subtasks {
                    out.push(AppEvent::ItemSubtasksChanged {
                        id: post_it.id.clone(),
                        subtasks: post_it.subtasks.clone(),
                    });
                }
                if pre_it.files != post_it.files {
                    out.push(AppEvent::ItemFilesChanged {
                        id: post_it.id.clone(),
                        files: post_it.files.clone(),
                    });
                }
                if pre_it.when != post_it.when || pre_it.when_zoned != post_it.when_zoned {
                    out.push(AppEvent::ItemWhenChanged {
                        id: post_it.id.clone(),
                        when_zone: zone_of(&post_it.when_zoned),
                        when: post_it.when.clone(),
                        open_index: if pre_it.is_listed() { None } else { open_index },
                    });
                }
                if pre_it.when_suggested != post_it.when_suggested {
                    out.push(AppEvent::ItemWhenSuggestedChanged {
                        id: post_it.id.clone(),
                        when_suggested: post_it.when_suggested.clone(),
                    });
                }
                if pre_it.duration != post_it.duration {
                    out.push(AppEvent::ItemDurationChanged {
                        id: post_it.id.clone(),
                        duration: post_it.duration,
                    });
                }
                if pre_it.place != post_it.place {
                    out.push(AppEvent::ItemPlaceChanged {
                        id: post_it.id.clone(),
                        place: post_it.place.clone(),
                    });
                }
                if pre_it.state != post_it.state
                    || pre_it.lifecycle_at != post_it.lifecycle_at
                    || pre_it.started_at != post_it.started_at
                    || pre_it.done_at != post_it.done_at
                    || pre_it.binned_at != post_it.binned_at
                {
                    out.push(AppEvent::ItemLifecycleChanged {
                        id: post_it.id.clone(),
                        state: post_it.state,
                        lifecycle_at: post_it.lifecycle_at,
                        started_at: post_it.started_at,
                        done_at: post_it.done_at,
                        binned_at: post_it.binned_at,
                        open_index,
                    });
                }
                if pre_it.event != post_it.event {
                    out.push(AppEvent::ItemEventChanged {
                        id: post_it.id.clone(),
                        event: post_it.event,
                    });
                }
                if pre_it.list_id != post_it.list_id {
                    out.push(AppEvent::ItemListChanged {
                        id: post_it.id.clone(),
                        list_id: post_it.list_id.clone(),
                        open_index,
                    });
                }
                if pre_idx != post_idx {
                    out.push(AppEvent::ItemMoved {
                        id: post_it.id.clone(),
                        open_index,
                    });
                }
            }
        }
    }
}

/// Diff two ordered slices of `ListView`. Mirror of `diff_items` for
/// the lists root container.
fn diff_lists(pre: &[ListView], post: &[ListView], out: &mut Vec<AppEvent>) {
    let pre_by_id: HashMap<&str, (usize, &ListView)> = pre
        .iter()
        .enumerate()
        .map(|(i, l)| (l.id.as_str(), (i, l)))
        .collect();
    let post_by_id: HashMap<&str, (usize, &ListView)> = post
        .iter()
        .enumerate()
        .map(|(i, l)| (l.id.as_str(), (i, l)))
        .collect();

    for l in pre {
        if !post_by_id.contains_key(l.id.as_str()) {
            out.push(AppEvent::ListRemoved { id: l.id.clone() });
        }
    }
    for (post_idx, post_l) in post.iter().enumerate() {
        match pre_by_id.get(post_l.id.as_str()) {
            None => {
                out.push(AppEvent::ListAdded {
                    id: post_l.id.clone(),
                    name: post_l.name.clone(),
                    created_at: post_l.created_at,
                    archived_at: post_l.archived_at,
                    parent: post_l.parent.clone(),
                    index: post_idx,
                });
            }
            Some(&(pre_idx, pre_l)) => {
                if pre_l.name != post_l.name {
                    out.push(AppEvent::ListRenamed {
                        id: post_l.id.clone(),
                        name: post_l.name.clone(),
                    });
                }
                if pre_l.icon != post_l.icon {
                    out.push(AppEvent::ListIconChanged {
                        id: post_l.id.clone(),
                        icon: post_l.icon.clone(),
                    });
                }
                if pre_l.default_view != post_l.default_view {
                    out.push(AppEvent::ListDefaultViewChanged {
                        id: post_l.id.clone(),
                        view: post_l.default_view,
                    });
                }
                if pre_l.archived_at != post_l.archived_at {
                    out.push(AppEvent::ListArchivedChanged {
                        id: post_l.id.clone(),
                        archived_at: post_l.archived_at,
                    });
                }
                if pre_l.parent != post_l.parent {
                    out.push(AppEvent::ListParentChanged {
                        id: post_l.id.clone(),
                        parent: post_l.parent.clone(),
                    });
                }
                if pre_idx != post_idx {
                    out.push(AppEvent::ListMoved {
                        id: post_l.id.clone(),
                        index: post_idx,
                    });
                }
            }
        }
    }
}

fn diff_settings(pre: &SettingsView, post: &SettingsView, out: &mut Vec<AppEvent>) {
    if pre != post {
        out.push(settings_changed(post));
    }
}

/// The `SettingsChanged` event for the settings as they now stand — the
/// one place the event's payload is assembled from a [`SettingsView`].
fn settings_changed(s: &SettingsView) -> AppEvent {
    AppEvent::SettingsChanged {
        inbox_view: s.inbox_view,
        doc_name: s.doc_name.clone(),
        calendar_hidden_docs: s.calendar_hidden_docs.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::crypto::Dek;

    /// The incremental index must always agree with a from-scratch
    /// recompute off the Loro containers.
    fn assert_open_projection_matches_doc(doc: &Doc) {
        let fresh = doc.compute_index();
        let guard = doc.item_index.lock().expect("item index mutex poisoned");
        assert_eq!(
            guard.open_by_list, fresh.open_by_list,
            "open_by_list out of sync with doc"
        );
        assert_eq!(
            guard.raw_orders, fresh.raw_orders,
            "raw order shadow out of sync with doc"
        );
        assert_eq!(guard.meta, fresh.meta, "item meta out of sync with doc");
        assert_eq!(
            guard.members, fresh.members,
            "list membership out of sync with doc"
        );
        assert_eq!(
            guard.open_members, fresh.open_members,
            "open membership out of sync with doc"
        );
        assert_eq!(
            guard.open_visible_counts, fresh.open_visible_counts,
            "open visible-entry counts out of sync with doc"
        );
        assert_eq!(
            guard.live_lists, fresh.live_lists,
            "live list ids out of sync with doc"
        );
    }

    /// spec/peer-id-plan.md: the `_with_peer` constructors bind the
    /// explicit peer, local commits carry it, and Loro's reserved
    /// `u64::MAX` is rejected.
    #[test]
    fn constructors_bind_explicit_peer() {
        let doc = Doc::new_with_peer(7).unwrap();
        assert_eq!(doc.peer_id(), 7);
        doc.add_item(LIST_INBOX, "carried by peer 7").unwrap();
        assert!(
            doc.oplog_vv().get(&7).copied().unwrap_or(0) > 0,
            "local commits must carry the explicit peer"
        );
        let doc = Doc::empty_with_peer(9).unwrap();
        assert_eq!(doc.peer_id(), 9);
        assert!(Doc::empty_with_peer(u64::MAX).is_err());
    }

    /// The index-narrowed reads return what the full walk filtered
    /// would, in the same order.
    #[test]
    fn narrowed_reads_match_the_full_walk() {
        let doc = Doc::new().unwrap();
        let work = doc.add_list("Work").unwrap();
        let gone = doc.add_list("Gone").unwrap();
        let mut ids = Vec::new();
        for (n, list) in [LIST_INBOX, work.as_str(), gone.as_str()]
            .into_iter()
            .cycle()
            .take(60)
            .enumerate()
        {
            ids.push(doc.add_item(list, &format!("item {n}")).unwrap());
        }
        for (n, id) in ids.iter().enumerate() {
            match n % 7 {
                1 => doc.set_item_done(id, true).unwrap(),
                2 => doc.set_item_binned(id, true).unwrap(),
                3 => doc.set_item_when(id, Some("2026-12-01")).unwrap(),
                4 => {
                    doc.set_item_done(id, true).unwrap();
                    doc.set_item_binned(id, true).unwrap();
                }
                _ => {}
            }
        }
        // A hand order in Work, and a list whose items fall to Inbox.
        doc.move_item(&ids[58], &work, 0).unwrap();
        doc.delete_list(&gone, DeleteListMode::ToInbox).unwrap();

        let ids_of = |items: Vec<ItemView>| items.into_iter().map(|i| i.id).collect::<Vec<_>>();
        let all = doc.all_items();
        let walk = |keep: fn(&ItemView) -> bool| {
            ids_of(all.iter().filter(|i| keep(i)).cloned().collect())
        };
        assert_eq!(ids_of(doc.open_items()), walk(ItemView::is_open));
        assert_eq!(ids_of(doc.binned_items()), walk(ItemView::is_binned));
        assert!(!doc.binned_items().is_empty());
        let mut counts = HashMap::<String, usize>::new();
        for item in all.iter().filter(|i| i.is_listed()) {
            *counts.entry(item.list_id.clone()).or_insert(0) += 1;
        }
        assert_eq!(doc.open_counts(), counts);
        for list in [LIST_INBOX, work.as_str(), gone.as_str()] {
            let mut full = doc.items_in_list(list, false);
            full.retain(ItemView::is_listed);
            assert_eq!(ids_of(doc.open_items_in_list(list)), ids_of(full));
            for keep in [false, true] {
                let mut full = doc.items_in_list(LIST_INBOX, false);
                full.retain(|i| i.is_listed() || (keep && !i.is_open() && i.when.is_none()));
                assert_eq!(
                    ids_of(crate::inbox::doc_rows(&doc, |_| keep)),
                    ids_of(full)
                );
            }
        }
    }

    /// A probe, not a test: what the nav's reads cost at the shape of
    /// `bench_mutation_terms_at_13k`. Run with:
    ///   cargo test -p monoplan-core --release bench_nav_reads_at_13k -- --ignored --nocapture
    #[test]
    #[ignore]
    fn bench_nav_reads_at_13k() {
        use std::time::Instant;
        let doc = Doc::new().unwrap();
        let texts: Vec<String> = (0..13_000).map(|i| format!("item number {i}")).collect();
        let refs: Vec<&str> = texts.iter().map(String::as_str).collect();
        let ids = doc.add_items_at(LIST_INBOX, &refs, 0).unwrap();
        let done: Vec<&str> = ids[..12_700].iter().map(String::as_str).collect();
        doc.set_items_done(&done, true).unwrap();
        let binned: Vec<&str> = ids[12_700..12_800].iter().map(String::as_str).collect();
        doc.set_items_binned(&binned, true).unwrap();
        let time = |name: &str, f: &dyn Fn() -> usize| {
            let t = Instant::now();
            let n = f();
            println!("{name:<28} {:?} ({n})", t.elapsed());
        };
        time("all_items", &|| doc.all_items().len());
        time("items_in_list(inbox)", &|| doc.items_in_list(LIST_INBOX, false).len());
        time("open_items", &|| doc.open_items().len());
        time("open_items_in_list(inbox)", &|| doc.open_items_in_list(LIST_INBOX).len());
        time("inbox::doc_rows", &|| crate::inbox::doc_rows(&doc, |_| false).len());
        time("binned_items", &|| doc.binned_items().len());
        time("open_counts", &|| doc.open_counts().len());
    }

    /// Not a correctness test — a quick order-of-magnitude probe for
    /// the per-mutation cost terms at a realistic lifetime-item count.
    /// Run with:
    ///   cargo test -p monoplan-core --release bench_mutation_terms_at_13k -- --ignored --nocapture
    #[test]
    #[ignore]
    fn bench_mutation_terms_at_13k() {
        use std::time::Instant;
        let dek = Dek::generate();
        let doc = Doc::new().unwrap();
        // ~13k lifetime items: 200 open in main, the rest done — the
        // user-reported shape (many small lists, large Done history).
        let texts: Vec<String> = (0..13_000).map(|i| format!("item number {i}")).collect();
        let refs: Vec<&str> = texts.iter().map(String::as_str).collect();
        let ids = doc.add_items_at(LIST_INBOX, &refs, 0).unwrap();
        let done_refs: Vec<&str> = ids[..12_800].iter().map(String::as_str).collect();
        doc.set_items_done(&done_refs, true).unwrap();
        let _ = doc.drain_events();

        let t = Instant::now();
        let id = doc.add_item(LIST_INBOX, "one more").unwrap();
        println!("add_item:            {:?}", t.elapsed());

        let t = Instant::now();
        doc.set_item_done(&id, true).unwrap();
        println!("set_item_done:       {:?}", t.elapsed());

        let t = Instant::now();
        doc.set_items_binned(&[ids[12_900].as_str()], true).unwrap();
        println!("set_items_binned(1): {:?}", t.elapsed());

        let t = Instant::now();
        let blob = doc.pending_export(&dek).unwrap();
        println!(
            "pending_export:      {:?} ({} bytes)",
            t.elapsed(),
            blob.map(|b| b.ciphertext.len()).unwrap_or(0)
        );

        let t = Instant::now();
        let snap = doc.snapshot_blob(&dek).unwrap();
        println!(
            "snapshot_blob:       {:?} ({} bytes)",
            t.elapsed(),
            snap.ciphertext.len()
        );

        let t = Instant::now();
        let all: Vec<ItemView> = doc.iter_items().collect();
        println!(
            "iter_items.collect:  {:?} ({} items)",
            t.elapsed(),
            all.len()
        );

        let t = Instant::now();
        doc.rebuild_index();
        println!("rebuild_index:       {:?}", t.elapsed());
        let _ = doc.drain_events();

        // Match a real browser session: persisted history is loaded before
        // the user performs the move, so the UndoManager only owns the
        // current session's action rather than the 13k-item fixture setup.
        let saved = doc.save().unwrap();
        let doc = Doc::load(&saved).unwrap();
        doc.move_item(&ids[12_999], LIST_INBOX, 0).unwrap();
        let _ = doc.drain_events();
        let t = Instant::now();
        assert!(doc.undo().unwrap());
        println!("undo_move:            {:?}", t.elapsed());
        println!("  events emitted:    {}", doc.drain_events().len());
        let t = Instant::now();
        assert!(doc.redo().unwrap());
        println!("redo_move:            {:?}", t.elapsed());
        println!("  events emitted:    {}", doc.drain_events().len());

        let doc = Doc::load(&saved).unwrap();
        for (index, id) in ids[12_980..13_000].iter().enumerate() {
            doc.move_item(id, LIST_INBOX, index).unwrap();
        }
        let _ = doc.drain_events();
        let t = Instant::now();
        for _ in 0..20 {
            assert!(doc.undo().unwrap());
        }
        println!("undo_20_moves:         {:?}", t.elapsed());
        println!("  events emitted:    {}", doc.drain_events().len());

        // Remote-frame cost on a peer at the same size: one op in, how
        // long to apply + translate?
        let mut a = Doc::new().unwrap();
        let texts2: Vec<String> = (0..13_000).map(|i| format!("item number {i}")).collect();
        let refs2: Vec<&str> = texts2.iter().map(String::as_str).collect();
        let a_ids = a.add_items_at(LIST_INBOX, &refs2, 0).unwrap();
        let seed = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let mut b = Doc::empty();
        b.apply_remote(&dek, &seed).unwrap();
        let _ = a.drain_events();
        let _ = b.drain_events();
        a.set_item_done(&a_ids[6_500], true).unwrap();
        let frame = a.pending_export(&dek).unwrap().unwrap();
        let t = Instant::now();
        b.apply_remote(&dek, &frame).unwrap();
        println!("apply_remote(1 op):  {:?}", t.elapsed());
        let evs = b.drain_events();
        println!("  events emitted:    {}", evs.len());
    }

    #[test]
    fn new_doc_has_no_persisted_lists() {
        // Main is a reserved id with no ListMeta row, and there are no
        // seeded user lists — genesis stays a clean baseline; starter
        // content is seeded client-side (see App.tsx / the CLI init path).
        let doc = Doc::new().unwrap();
        let lists = doc.all_lists();
        assert!(lists.is_empty());
        assert!(!lists.iter().any(|l| l.id == LIST_INBOX));
    }

    #[test]
    fn add_item_to_main_works_without_list_meta_row() {
        // `LIST_INBOX` is virtual — items can address it even though
        // no ListMeta row exists for it.
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "milk").unwrap();
        assert_eq!(doc.get_item(&id).unwrap().list_id, LIST_INBOX);
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![id]);
    }

    #[test]
    fn no_document_wide_item_movable_list_remains() {
        // Success criterion for the v2 schema: `items` is a map keyed
        // by item id, ordering lives in per-list order containers, and
        // the old global MovableList root never materializes.
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let other = doc.add_list("Other").unwrap();
        let b = doc.add_item(&other, "b").unwrap();

        assert!(doc.items().get(&a).is_some());
        assert!(doc.items().get(&b).is_some());
        // Inbox is a queue: its capture writes no order entry
        // (`spec/inbox-plan.md`).
        assert_eq!(doc.order_list(LIST_INBOX).len(), 0);
        assert_eq!(doc.order_list(&other).len(), 1);
        // The v1 root (`items` as a MovableList) is a different
        // container type entirely and stays empty.
        assert_eq!(doc.inner.get_movable_list(ROOT_ITEMS).len(), 0);
    }

    #[test]
    fn reordering_one_list_does_not_touch_other_order_containers() {
        let doc = Doc::new().unwrap();
        let mine = doc.add_list("Mine").unwrap();
        let other = doc.add_list("Other").unwrap();
        let a = doc.add_item(&mine, "a").unwrap();
        let _b = doc.add_item(&mine, "b").unwrap();
        let o1 = doc.add_item(&other, "o1").unwrap();
        let o2 = doc.add_item(&other, "o2").unwrap();

        let other_before: Vec<Option<OrderEntry>> = {
            let order = doc.order_list(&other);
            (0..order.len())
                .map(|i| scalar_entry_at(&order, i))
                .collect()
        };
        let vv_before = doc.oplog_vv();

        doc.move_item(&a, &mine, 1).unwrap();

        let other_after: Vec<Option<OrderEntry>> = {
            let order = doc.order_list(&other);
            (0..order.len())
                .map(|i| scalar_entry_at(&order, i))
                .collect()
        };
        assert_eq!(other_before, other_after);
        assert_eq!(doc.open_item_ids(&other), vec![o1, o2]);
        assert!(doc.oplog_vv() != vv_before, "the reorder itself committed");
    }

    #[test]
    fn move_list_refuses_main() {
        let doc = Doc::new().unwrap();
        assert!(matches!(
            doc.move_list(LIST_INBOX, 0).unwrap_err(),
            DocError::CannotMoveBuiltin(_)
        ));
    }

    #[test]
    fn rename_list_refuses_main() {
        let doc = Doc::new().unwrap();
        assert!(matches!(
            doc.rename_list(LIST_INBOX, "Today").unwrap_err(),
            DocError::CannotRenameBuiltin(_)
        ));
    }

    #[test]
    fn set_list_icon_round_trips_and_clears() {
        let doc = Doc::new().unwrap();
        let list = doc.add_list("Work").unwrap();
        let _ = doc.drain_events();

        // Set → stored on the view + ListIconChanged emitted.
        doc.set_list_icon(&list, "📥").unwrap();
        assert_eq!(
            doc.get_list_meta(&list).unwrap().icon.as_deref(),
            Some("📥")
        );
        assert!(doc.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ListIconChanged { id, icon } if id == &list && icon.as_deref() == Some("📥")
        )));

        // No-op when unchanged (no phantom event).
        doc.set_list_icon(&list, "📥").unwrap();
        assert!(doc.drain_events().is_empty());

        // Empty clears → view drops the icon, event carries None.
        doc.set_list_icon(&list, "   ").unwrap();
        assert_eq!(doc.get_list_meta(&list).unwrap().icon, None);
        assert!(doc.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ListIconChanged { id, icon: None } if id == &list
        )));
    }

    #[test]
    fn set_list_icon_refuses_main() {
        let doc = Doc::new().unwrap();
        assert!(matches!(
            doc.set_list_icon(LIST_INBOX, "📥").unwrap_err(),
            DocError::CannotRenameBuiltin(_)
        ));
    }

    #[test]
    fn set_default_view_round_trips_and_clears() {
        let doc = Doc::new().unwrap();
        let list = doc.add_list("Work").unwrap();
        let _ = doc.drain_events();

        let board_nodone = DefaultView {
            board: true,
            lanes: LaneSet::ALL.with(WorkflowState::Done, false),
        };
        doc.set_default_view(&list, Some(board_nodone)).unwrap();
        assert_eq!(
            doc.get_list_meta(&list).unwrap().default_view,
            Some(board_nodone)
        );
        assert!(doc.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ListDefaultViewChanged { id, view: Some(v) }
                if id == &list && *v == board_nodone
        )));

        // No-op when unchanged (no phantom event / undo step).
        doc.set_default_view(&list, Some(board_nodone)).unwrap();
        assert!(doc.drain_events().is_empty());

        // Clearing drops the key and reports "no saved default".
        doc.set_default_view(&list, None).unwrap();
        assert_eq!(doc.get_list_meta(&list).unwrap().default_view, None);
        assert!(doc.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ListDefaultViewChanged { id, view: None } if id == &list
        )));
    }

    #[test]
    fn display_settings_are_excluded_from_workspace_undo() {
        let doc = Doc::new().unwrap();
        let list = doc.add_list("Work").unwrap();
        doc.rename_list(&list, "Renamed").unwrap();

        let board = DefaultView {
            board: true,
            lanes: LaneSet::ALL,
        };
        doc.set_default_view(&list, Some(board)).unwrap();
        doc.set_default_view(LIST_INBOX, Some(board)).unwrap();
        doc.set_calendar_doc_hidden("other-doc", true).unwrap();

        // Undo reverses the rename, the last edit, and leaves every
        // display setting as it was set.
        assert!(doc.undo().unwrap());
        let meta = doc.get_list_meta(&list).unwrap();
        assert_eq!(meta.name, "Work");
        assert_eq!(meta.default_view, Some(board));
        let settings = doc.get_settings();
        assert_eq!(settings.inbox_view, Some(board));
        assert_eq!(settings.calendar_hidden_docs, vec!["other-doc".to_string()]);

        // And they did not clear the redo stack either.
        assert!(doc.redo().unwrap());
        assert_eq!(doc.get_list_meta(&list).unwrap().name, "Renamed");
    }

    #[test]
    fn set_default_view_on_inbox_lands_in_settings() {
        let doc = Doc::new().unwrap();
        let _ = doc.drain_events();

        // Inbox has no ListMeta row, so its default rides on the
        // doc-level settings map and its settings event.
        doc.set_default_view(LIST_INBOX, Some(DefaultView::BOARD))
            .unwrap();
        assert_eq!(doc.get_settings().inbox_view, Some(DefaultView::BOARD));
        assert!(doc.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::SettingsChanged {
                inbox_view: Some(v),
                ..
            } if *v == DefaultView::BOARD
        )));

        doc.set_default_view(LIST_INBOX, Some(DefaultView::BOARD))
            .unwrap();
        assert!(doc.drain_events().is_empty());

        doc.set_default_view(LIST_INBOX, None).unwrap();
        assert_eq!(doc.get_settings().inbox_view, None);
    }

    #[test]
    fn default_view_encoding_round_trips() {
        let no_done = LaneSet::ALL.with(WorkflowState::Done, false);
        let two_lanes: LaneSet = [WorkflowState::InProgress, WorkflowState::Done]
            .into_iter()
            .collect();
        for view in [
            DefaultView::LIST,
            DefaultView::BOARD,
            DefaultView {
                board: true,
                lanes: no_done,
            },
            DefaultView {
                board: true,
                lanes: two_lanes,
            },
        ] {
            assert_eq!(DefaultView::parse(&view.encode()), Some(view));
        }
        // Lanes list in ladder order, and the full set is bare "board".
        assert_eq!(
            DefaultView {
                board: true,
                lanes: two_lanes,
            }
            .encode(),
            "board:in_progress,done"
        );
        assert_eq!(
            DefaultView {
                board: true,
                lanes: no_done,
            }
            .encode(),
            "board:backlog,todo,in_progress,review"
        );
        assert_eq!(
            DefaultView::parse("board:backlog,todo,in_progress,review,done"),
            Some(DefaultView::BOARD)
        );
        // Parsing is set-like: order and repeats don't matter.
        assert_eq!(
            DefaultView::parse("board:done,in_progress,done"),
            Some(DefaultView {
                board: true,
                lanes: two_lanes,
            })
        );
        // The list lens carries no lane state.
        assert_eq!(
            DefaultView {
                board: false,
                lanes: no_done,
            }
            .encode(),
            "list"
        );
        // An empty set never reaches the register.
        assert_eq!(
            DefaultView {
                board: true,
                lanes: LaneSet::NONE,
            }
            .encode(),
            "board"
        );
        // A value written by a future client reads as "no saved
        // default" rather than something wrong.
        assert_eq!(DefaultView::parse("calendar"), None);
        assert_eq!(DefaultView::parse("board:"), None);
        assert_eq!(DefaultView::parse("board:blocked"), None);
        assert_eq!(DefaultView::parse("board:done,"), None);
        assert_eq!(DefaultView::parse(""), None);
    }

    #[test]
    fn remote_default_view_change_emits_event() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let list = a.add_list("Work").unwrap();
        let seed = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let mut b = Doc::empty();
        b.apply_remote(&dek, &seed).unwrap();
        let _ = b.drain_events();

        a.set_default_view(&list, Some(DefaultView::BOARD)).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &blob).unwrap();
        assert_eq!(
            b.get_list_meta(&list).unwrap().default_view,
            Some(DefaultView::BOARD)
        );
        assert!(b.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ListDefaultViewChanged { id, view: Some(v) }
                if id == &list && *v == DefaultView::BOARD
        )));
    }

    #[test]
    fn export_import_carries_default_view() {
        let src = Doc::new().unwrap();
        let list = src.add_list("Work").unwrap();
        let nodone = DefaultView {
            board: true,
            lanes: LaneSet::ALL.with(WorkflowState::Done, false),
        };
        src.set_default_view(&list, Some(nodone)).unwrap();
        src.set_default_view(LIST_INBOX, Some(DefaultView::BOARD))
            .unwrap();
        src.add_item(&list, "a").unwrap();

        let export = src.export_json();
        assert_eq!(export.settings.inbox_view.as_deref(), Some("board"));
        let exported = export
            .lists
            .iter()
            .find(|l| l.id == list)
            .expect("user list exported");
        assert_eq!(
            exported.view.as_deref(),
            Some("board:backlog,todo,in_progress,review")
        );

        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();
        let imported = dst
            .all_lists()
            .into_iter()
            .find(|l| l.name == "Work")
            .expect("user list imported");
        assert_eq!(imported.default_view, Some(nodone));
    }

    #[test]
    fn import_drops_unknown_default_view() {
        let export = JsonExport {
            version: 1,
            settings: ExportSettings { inbox_view: None },
            lists: vec![ExportList {
                id: "src-list".to_string(),
                name: "Work".to_string(),
                icon: None,
                view: Some("hologram".to_string()),
                archived_at: None,
                created_at: Some(1),
                builtin: false,
                parent: None,
            }],
            items: vec![],
            focus: vec![],
        };
        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();
        let imported = dst
            .all_lists()
            .into_iter()
            .find(|l| l.name == "Work")
            .expect("user list imported");
        assert_eq!(imported.default_view, None);
    }

    // ---------- archive (`spec/data-model.md` "Archived lists") ----------

    #[test]
    fn archive_round_trips_and_is_noop_when_unchanged() {
        let doc = Doc::new().unwrap();
        let list = doc.add_list("Work").unwrap();
        let _ = doc.drain_events();

        // Archive → timestamp stored, exactly one archive event.
        doc.set_list_archived(&list, true).unwrap();
        let archived_at = doc.get_list_meta(&list).unwrap().archived_at;
        assert!(archived_at.is_some());
        let evs = doc.drain_events();
        assert_eq!(evs.len(), 1, "exactly one event expected: {evs:?}");
        assert!(matches!(
            &evs[0],
            AppEvent::ListArchivedChanged { id, archived_at: at }
                if id == &list && *at == archived_at
        ));

        // Re-archiving is a no-op: no commit, no event, timestamp kept.
        doc.set_list_archived(&list, true).unwrap();
        assert!(doc.drain_events().is_empty());
        assert_eq!(doc.get_list_meta(&list).unwrap().archived_at, archived_at);

        // Unarchive → key deleted, exactly the inverse event.
        doc.set_list_archived(&list, false).unwrap();
        assert_eq!(doc.get_list_meta(&list).unwrap().archived_at, None);
        let evs = doc.drain_events();
        assert_eq!(evs.len(), 1, "exactly one event expected: {evs:?}");
        assert!(matches!(
            &evs[0],
            AppEvent::ListArchivedChanged {
                id,
                archived_at: None
            } if id == &list
        ));

        // Re-unarchiving is a no-op too.
        doc.set_list_archived(&list, false).unwrap();
        assert!(doc.drain_events().is_empty());
    }

    #[test]
    fn archive_refuses_inbox() {
        let doc = Doc::new().unwrap();
        assert!(matches!(
            doc.set_list_archived(LIST_INBOX, true).unwrap_err(),
            DocError::CannotDeleteBuiltin(_)
        ));
        assert!(matches!(
            doc.set_list_archived(LIST_INBOX, false).unwrap_err(),
            DocError::CannotDeleteBuiltin(_)
        ));
    }

    #[test]
    fn archive_preserves_items_metadata_and_focus() {
        let doc = Doc::new().unwrap();
        let list = doc.add_list("Work").unwrap();
        doc.set_list_icon(&list, "🎯").unwrap();
        doc.set_default_view(&list, Some(DefaultView::BOARD))
            .unwrap();

        // A list with every lifecycle represented, notes, a date, a
        // manual reorder, and a Focus ref.
        let a = doc.add_item(&list, "a").unwrap();
        let b = doc.add_item(&list, "b").unwrap();
        let c = doc.add_item(&list, "c").unwrap();
        let d = doc.add_item(&list, "d").unwrap();
        set_notes(&doc, &a, "some notes");
        doc.set_item_when(&a, Some("2026-09-01")).unwrap();
        doc.set_item_lifecycle(&b, ItemLifecycle::InProgress)
            .unwrap();
        doc.set_item_done(&c, true).unwrap();
        doc.set_item_binned(&d, true).unwrap();
        doc.move_item(&a, &list, 1).unwrap();
        doc.add_to_focus(&a, 0).unwrap();

        let pre_meta = doc.get_list_meta(&list).unwrap();
        let pre_items: Vec<ItemView> = doc.items_in_list(&list, true);
        let pre_resolved: Vec<String> = pre_items.iter().map(|i| i.id.clone()).collect();
        let pre_focus = doc.focus_refs();
        let pre_locations: Vec<String> = pre_resolved
            .iter()
            .map(|id| read_string(&doc.find_item(id).unwrap(), KEY_LOCATION).unwrap())
            .collect();
        let _ = doc.drain_events();

        doc.set_list_archived(&list, true).unwrap();

        // Exactly one event — no item / order / lifecycle / focus events.
        let evs = doc.drain_events();
        assert_eq!(evs.len(), 1, "archive must be metadata-only: {evs:?}");
        assert!(matches!(&evs[0], AppEvent::ListArchivedChanged { .. }));

        // Every item field, location (list + placement), and the
        // resolved order survive untouched.
        let post_items: Vec<ItemView> = doc.items_in_list(&list, true);
        assert_eq!(post_items, pre_items);
        let post_locations: Vec<String> = pre_resolved
            .iter()
            .map(|id| read_string(&doc.find_item(id).unwrap(), KEY_LOCATION).unwrap())
            .collect();
        assert_eq!(post_locations, pre_locations);
        assert_eq!(doc.focus_refs(), pre_focus);

        // List metadata survives; only `archived_at` changed.
        let post_meta = doc.get_list_meta(&list).unwrap();
        assert_eq!(post_meta.name, pre_meta.name);
        assert_eq!(post_meta.icon, pre_meta.icon);
        assert_eq!(post_meta.default_view, pre_meta.default_view);
        assert_eq!(post_meta.created_at, pre_meta.created_at);
        assert!(post_meta.archived_at.is_some());

        // The canonical projection still contains the archived list.
        assert!(doc.all_lists().iter().any(|l| l.id == list));
        assert!(doc.active_lists().iter().all(|l| l.id != list));

        // Unarchive restores the exact pre-archive metadata.
        doc.set_list_archived(&list, false).unwrap();
        assert_eq!(doc.get_list_meta(&list).unwrap(), pre_meta);
        assert_eq!(doc.items_in_list(&list, true), pre_items);
        assert_eq!(doc.focus_refs(), pre_focus);
    }

    #[test]
    fn archive_undo_redo_round_trips() {
        let doc = Doc::new().unwrap();
        let list = doc.add_list("Work").unwrap();
        doc.set_list_archived(&list, true).unwrap();
        let archived_at = doc.get_list_meta(&list).unwrap().archived_at;
        let _ = doc.drain_events();

        assert!(doc.undo().unwrap());
        assert_eq!(doc.get_list_meta(&list).unwrap().archived_at, None);
        assert!(doc.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ListArchivedChanged {
                id,
                archived_at: None
            } if id == &list
        )));

        assert!(doc.redo().unwrap());
        assert_eq!(doc.get_list_meta(&list).unwrap().archived_at, archived_at);
        assert!(doc.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ListArchivedChanged { id, archived_at: at }
                if id == &list && *at == archived_at
        )));
    }

    #[test]
    fn remote_archive_change_emits_event() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let list = a.add_list("Work").unwrap();
        let seed = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let mut b = Doc::empty();
        b.apply_remote(&dek, &seed).unwrap();
        let _ = b.drain_events();

        a.set_list_archived(&list, true).unwrap();
        let expected = a.get_list_meta(&list).unwrap().archived_at;
        let blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &blob).unwrap();
        assert_eq!(b.get_list_meta(&list).unwrap().archived_at, expected);
        assert!(b.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ListArchivedChanged { id, archived_at: at }
                if id == &list && *at == expected
        )));
    }

    #[test]
    fn snapshot_events_carry_archive_state() {
        let doc = Doc::new().unwrap();
        let active = doc.add_list("Active").unwrap();
        let archived = doc.add_list("Old").unwrap();
        doc.set_list_archived(&archived, true).unwrap();
        let expected = doc.get_list_meta(&archived).unwrap().archived_at;

        let evs = doc.snapshot_events();
        assert!(evs.iter().any(|e| matches!(
            e,
            AppEvent::ListAdded {
                id,
                archived_at: None,
                ..
            } if id == &active
        )));
        assert!(evs.iter().any(|e| matches!(
            e,
            AppEvent::ListAdded { id, archived_at: at, .. }
                if id == &archived && *at == expected
        )));
    }

    #[test]
    fn export_import_round_trips_archived_at() {
        let src = Doc::new().unwrap();
        let list = src.add_list("Old").unwrap();
        src.set_list_archived(&list, true).unwrap();
        let expected = src.get_list_meta(&list).unwrap().archived_at;

        let export = src.export_json();
        let exported = export
            .lists
            .iter()
            .find(|l| l.id == list)
            .expect("user list exported");
        assert_eq!(exported.archived_at, expected);

        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();
        let imported = dst
            .all_lists()
            .into_iter()
            .find(|l| l.name == "Old")
            .expect("user list imported");
        assert_eq!(imported.archived_at, expected);
    }

    #[test]
    fn old_exports_without_archived_at_import_as_active() {
        // A pre-archive export (no `archivedAt` on any list) must parse
        // and import every list as active.
        let json = r#"{
            "version": 1,
            "settings": { "showListCounts": false },
            "lists": [
                { "id": "inbox", "name": "Inbox", "createdAt": null, "builtin": true },
                { "id": "src", "name": "Work", "createdAt": 1, "builtin": false }
            ],
            "items": []
        }"#;
        let doc = Doc::new().unwrap();
        doc.import_json_str(json).unwrap();
        let imported = doc
            .all_lists()
            .into_iter()
            .find(|l| l.name == "Work")
            .expect("user list imported");
        assert_eq!(imported.archived_at, None);
    }

    #[test]
    fn fingerprint_includes_archive_state() {
        let doc = Doc::new().unwrap();
        let list = doc.add_list("Work").unwrap();
        let before = doc.fingerprint();
        doc.set_list_archived(&list, true).unwrap();
        assert_ne!(doc.fingerprint(), before, "archive must change the hash");
        doc.set_list_archived(&list, false).unwrap();
        assert_eq!(
            doc.fingerprint(),
            before,
            "unarchive deletes the key, restoring the exact logical state"
        );
    }

    #[test]
    fn move_active_list_addresses_active_projection() {
        let doc = Doc::new().unwrap();
        let a = doc.add_list("A").unwrap();
        let b = doc.add_list("B").unwrap();
        let c = doc.add_list("C").unwrap();
        let d = doc.add_list("D").unwrap();
        // Archive B so the raw container holds an archived row *between*
        // active rows: raw [A, B✕, C, D], active [A, C, D].
        doc.set_list_archived(&b, true).unwrap();
        let _ = doc.drain_events();

        let active_ids =
            |doc: &Doc| -> Vec<String> { doc.active_lists().into_iter().map(|l| l.id).collect() };
        assert_eq!(active_ids(&doc), vec![a.clone(), c.clone(), d.clone()]);

        // Active index 0 for D must land it before A, not at raw slot 0
        // of some archived-aware miscount.
        doc.move_list(&d, 0).unwrap();
        assert_eq!(active_ids(&doc), vec![d.clone(), a.clone(), c.clone()]);
        // The archived row keeps its relative place in the raw order.
        let raw: Vec<String> = doc.all_lists().into_iter().map(|l| l.id).collect();
        assert_eq!(raw, vec![d.clone(), a.clone(), b.clone(), c.clone()]);
        // The emitted index addresses the full `all_lists` projection.
        let evs = doc.drain_events();
        assert!(matches!(
            &evs[..],
            [AppEvent::ListMoved { id, index: 0 }] if id == &d
        ));

        // Move D to the middle of the actives (active index 1: between A
        // and C, which straddles the archived B in raw order).
        doc.move_list(&d, 1).unwrap();
        assert_eq!(active_ids(&doc), vec![a.clone(), d.clone(), c.clone()]);

        // Past-end lands after the last active list.
        doc.move_list(&a, 99).unwrap();
        assert_eq!(active_ids(&doc), vec![d.clone(), c.clone(), a.clone()]);

        // Moving to the slot it already occupies is a no-op.
        let _ = doc.drain_events();
        doc.move_list(&a, 2).unwrap();
        assert!(doc.drain_events().is_empty());
    }

    #[test]
    fn remote_icon_change_emits_list_icon_changed() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let list = a.add_list("Work").unwrap();
        let seed = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let mut b = Doc::empty();
        b.apply_remote(&dek, &seed).unwrap();
        let _ = b.drain_events();

        // A sets an icon; the op replays into B as a ListIconChanged.
        a.set_list_icon(&list, "🎯").unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &blob).unwrap();
        assert_eq!(b.get_list_meta(&list).unwrap().icon.as_deref(), Some("🎯"));
        assert!(b.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ListIconChanged { id, icon } if id == &list && icon.as_deref() == Some("🎯")
        )));
    }

    #[test]
    fn add_item_round_trips_through_get() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "buy milk").unwrap();
        let view = doc.get_item(&id).unwrap();
        assert_eq!(view.text, "buy milk");
        assert_eq!(view.list_id, LIST_INBOX);
        assert!(!view.is_done());
        assert!(!view.is_binned());
    }

    #[test]
    fn add_item_without_author_writes_no_created_by() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "x").unwrap();
        assert_eq!(doc.get_item(&id).unwrap().created_by, None);
        let map = doc.find_item(&id).unwrap();
        assert!(
            map.get(KEY_CREATED_BY).is_none(),
            "no key when unattributed"
        );
        let evs = doc.drain_events();
        assert!(evs.iter().any(|e| matches!(
            e,
            AppEvent::ItemAdded { id: eid, created_by: None, .. } if eid == &id
        )));
    }

    #[test]
    fn add_item_with_author_stamps_created_by_on_item_and_event() {
        let mut doc = Doc::new().unwrap();
        doc.set_author(Some("acct-1"));
        assert_eq!(doc.author(), Some("acct-1"));
        let _ = doc.drain_events();
        let id = doc.add_item(LIST_INBOX, "x").unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().created_by.as_deref(),
            Some("acct-1")
        );
        let evs = doc.drain_events();
        assert!(
            evs.iter().any(|e| matches!(
                e,
                AppEvent::ItemAdded { id: eid, created_by: Some(a), .. }
                    if eid == &id && a == "acct-1"
            )),
            "{evs:?}"
        );
        // Direct capture into an open lane takes the same path.
        let id2 = doc
            .add_item_in_state(LIST_INBOX, "y", WorkflowState::Todo)
            .unwrap();
        assert_eq!(
            doc.get_item(&id2).unwrap().created_by.as_deref(),
            Some("acct-1")
        );
    }

    #[test]
    fn set_author_trims_and_clears() {
        let mut doc = Doc::new().unwrap();
        doc.set_author(Some("  acct-2  "));
        assert_eq!(doc.author(), Some("acct-2"));
        doc.set_author(Some("   "));
        assert_eq!(doc.author(), None);
        doc.set_author(Some("acct-3"));
        doc.set_author(None);
        assert_eq!(doc.author(), None);
        let id = doc.add_item(LIST_INBOX, "x").unwrap();
        assert_eq!(doc.get_item(&id).unwrap().created_by, None);
    }

    #[test]
    fn created_by_survives_remote_import_and_json_round_trip() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        a.set_author(Some("acct-a"));
        let id = a.add_item(LIST_INBOX, "shared").unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();

        // The receiving replica reads the writer's id, not its own.
        let mut b = Doc::empty();
        b.set_author(Some("acct-b"));
        let _ = b.drain_events();
        b.apply_remote(&dek, &blob).unwrap();
        assert_eq!(
            b.get_item(&id).unwrap().created_by.as_deref(),
            Some("acct-a")
        );
        let evs = b.drain_events();
        assert!(evs.iter().any(|e| matches!(
            e,
            AppEvent::ItemAdded { id: eid, created_by: Some(who), .. }
                if eid == &id && who == "acct-a"
        )));

        // Export carries it; import counts as creation, so the importer's
        // own id replaces it, and an anonymous importer stamps none.
        let export = a.export_json();
        assert_eq!(export.items[0].created_by.as_deref(), Some("acct-a"));
        let mut c = Doc::new().unwrap();
        c.set_author(Some("acct-c"));
        c.import_json(&export).unwrap();
        let imported: Vec<_> = c.iter_items().filter(|i| i.text == "shared").collect();
        assert_eq!(imported.len(), 1);
        assert_eq!(imported[0].created_by.as_deref(), Some("acct-c"));
        let d = Doc::new().unwrap();
        d.import_json(&export).unwrap();
        let imported: Vec<_> = d.iter_items().filter(|i| i.text == "shared").collect();
        assert_eq!(imported[0].created_by, None);
    }

    #[test]
    fn empty_text_is_an_untitled_item() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "   ").unwrap();
        assert_eq!(doc.get_item(&id).unwrap().text, "");
        doc.edit_item_text(&id, " named ").unwrap();
        assert_eq!(doc.get_item(&id).unwrap().text, "named");
        doc.edit_item_text(&id, "").unwrap();
        assert_eq!(doc.get_item(&id).unwrap().text, "");
        // It survives an export and import.
        let other = Doc::new().unwrap();
        let summary = other.import_json(&doc.export_json()).unwrap();
        assert_eq!((summary.items_added, summary.items_skipped), (1, 0));
    }

    #[test]
    fn add_to_unknown_list_rejected() {
        let doc = Doc::new().unwrap();
        let err = doc.add_item("does-not-exist", "x").unwrap_err();
        assert!(matches!(err, DocError::ListNotFound(_)));
    }

    #[test]
    fn done_and_binned_are_orthogonal() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "thing").unwrap();
        doc.set_item_done(&id, true).unwrap();
        assert!(doc.get_item(&id).unwrap().is_done());
        // Binning a done item must keep it done.
        doc.set_item_binned(&id, true).unwrap();
        let v = doc.get_item(&id).unwrap();
        assert!(v.is_done(), "done state must survive binning");
        assert!(v.is_binned());
        // Restoring (unbinning) must keep it done.
        doc.set_item_binned(&id, false).unwrap();
        let v = doc.get_item(&id).unwrap();
        assert!(v.is_done(), "done state must survive restore");
        assert!(!v.is_binned());
        // Unmarking done leaves binned alone (already false here).
        doc.set_item_done(&id, false).unwrap();
        let v = doc.get_item(&id).unwrap();
        assert!(!v.is_done());
        assert!(!v.is_binned());
    }

    #[test]
    fn set_done_idempotent() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "thing").unwrap();
        doc.set_item_done(&id, true).unwrap();
        let first = doc.get_item(&id).unwrap().done_at.unwrap();
        let _ = doc.drain_events();
        doc.set_item_done(&id, true).unwrap();
        assert_eq!(doc.get_item(&id).unwrap().done_at, Some(first));
        assert!(doc.drain_events().is_empty(), "no-op must not emit events");
    }

    #[test]
    fn lifecycle_flips_do_not_touch_order_containers() {
        // Decision pinned by spec/data-model.md: done/binned are pure
        // item-map writes; the entry stays where it is so restore is
        // exact-position for free.
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        let c = doc.add_item(LIST_INBOX, "c").unwrap();
        let order_len_before = doc.order_list(LIST_INBOX).len();

        doc.set_item_done(&b, true).unwrap();
        assert_eq!(doc.order_list(LIST_INBOX).len(), order_len_before);
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![a.clone(), c.clone()]);

        doc.set_item_done(&b, false).unwrap();
        assert_eq!(doc.order_list(LIST_INBOX).len(), order_len_before);
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![a, b, c]);
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn empty_bin_removes_only_binned() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "keep").unwrap();
        let b = doc.add_item(LIST_INBOX, "drop").unwrap();
        doc.set_item_binned(&b, true).unwrap();
        let removed = doc.empty_bin().unwrap();
        assert_eq!(removed, 1);
        assert!(doc.get_item(&a).is_some());
        assert!(doc.get_item(&b).is_none());
    }

    #[test]
    fn delete_binned_only_works_for_binned() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "live").unwrap();
        assert!(matches!(
            doc.delete_binned(&id).unwrap_err(),
            DocError::NotBinned
        ));
        doc.set_item_binned(&id, true).unwrap();
        doc.delete_binned(&id).unwrap();
        assert!(doc.get_item(&id).is_none());
    }

    #[test]
    fn hard_delete_removes_order_entries() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let a = doc.add_item(&l, "a").unwrap();
        let b = doc.add_item(&l, "b").unwrap();
        doc.set_item_binned(&b, true).unwrap();
        assert_eq!(doc.order_list(&l).len(), 2);
        doc.delete_binned(&b).unwrap();
        assert_eq!(doc.order_list(&l).len(), 1);
        assert_eq!(doc.open_item_ids(&l), vec![a]);
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn delete_list_bins_items_and_relocates_to_main() {
        let doc = Doc::new().unwrap();
        let mylist = doc.add_list("Errands").unwrap();
        let id = doc.add_item(&mylist, "milk").unwrap();
        doc.delete_list(&mylist, DeleteListMode::ToBin).unwrap();
        let view = doc.get_item(&id).unwrap();
        assert_eq!(view.list_id, LIST_INBOX);
        assert!(view.is_binned(), "deleting a list bins its items");
    }

    #[test]
    fn delete_list_bins_open_items_and_leaves_closed_ones_in_inbox() {
        let doc = Doc::new().unwrap();
        let mylist = doc.add_list("Errands").unwrap();
        let open = doc.add_item(&mylist, "live").unwrap();
        let done = doc.add_item(&mylist, "done").unwrap();
        let binned = doc.add_item(&mylist, "binned").unwrap();
        doc.set_item_done(&done, true).unwrap();
        doc.set_item_binned(&binned, true).unwrap();
        let main_existing = doc.add_item(LIST_INBOX, "already here").unwrap();

        doc.delete_list(&mylist, DeleteListMode::ToBin).unwrap();

        for id in [&open, &done, &binned] {
            assert_eq!(doc.get_item(id).unwrap().list_id, LIST_INBOX);
        }
        // The open item is binned, so the open projection of Inbox is
        // unchanged (only the pre-existing item).
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![main_existing]);
        // The done item stays done and unbinned, now in Inbox; the open
        // and already-binned ones are in the bin.
        assert_eq!(doc.done_item_ids(), vec![done.clone()]);
        assert!(!doc.get_item(&done).unwrap().is_binned());
        let mut in_bin = doc.binned_item_ids();
        in_bin.sort();
        let mut expected = vec![open, binned];
        expected.sort();
        assert_eq!(in_bin, expected);
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn delete_main_refused() {
        let doc = Doc::new().unwrap();
        assert!(matches!(
            doc.delete_list(LIST_INBOX, DeleteListMode::ToBin)
                .unwrap_err(),
            DocError::CannotDeleteBuiltin(_)
        ));
    }

    #[test]
    fn new_doc_has_personal_settings_at_defaults() {
        let doc = Doc::new().unwrap();
        let s = doc.get_settings();
        assert_eq!(s.doc_name, None);
        assert!(s.calendar_hidden_docs.is_empty());
    }

    #[test]
    fn doc_name_round_trips_and_blank_clears() {
        let doc = Doc::new().unwrap();
        let _ = doc.drain_events();
        doc.set_doc_name(Some("  Team  ")).unwrap();
        assert_eq!(doc.get_settings().doc_name.as_deref(), Some("Team"));
        assert!(matches!(
            doc.drain_events().as_slice(),
            [AppEvent::SettingsChanged { doc_name: Some(n), .. }] if n == "Team"
        ));
        // Same name again: no commit, no event.
        doc.set_doc_name(Some("Team")).unwrap();
        assert!(doc.drain_events().is_empty());
        // Survives a snapshot round trip.
        let restored = Doc::load(&doc.save().unwrap()).unwrap();
        assert_eq!(restored.get_settings().doc_name.as_deref(), Some("Team"));
        // Blank un-names; the key is gone.
        doc.set_doc_name(Some("   ")).unwrap();
        assert_eq!(doc.get_settings().doc_name, None);
        assert!(doc.settings_map().get(KEY_DOC_NAME).is_none());
        doc.set_doc_name(None).unwrap();
        assert!(doc.drain_events().len() == 1);
    }

    #[test]
    fn calendar_hidden_docs_is_a_set_and_empties_its_key() {
        let doc = Doc::new().unwrap();
        let _ = doc.drain_events();
        doc.set_calendar_doc_hidden("doc-a", true).unwrap();
        doc.set_calendar_doc_hidden("doc-b", true).unwrap();
        // Re-hiding is a no-op: no duplicate, no event.
        doc.set_calendar_doc_hidden("doc-a", true).unwrap();
        assert_eq!(
            doc.get_settings().calendar_hidden_docs,
            vec!["doc-a".to_string(), "doc-b".to_string()]
        );
        let evs = doc.drain_events();
        assert_eq!(evs.len(), 2, "one event per real change: {evs:?}");
        assert!(matches!(
            &evs[1],
            AppEvent::SettingsChanged { calendar_hidden_docs, .. }
                if calendar_hidden_docs.len() == 2
        ));
        // Showing an unhidden doc is a no-op too.
        doc.set_calendar_doc_hidden("doc-c", false).unwrap();
        assert!(doc.drain_events().is_empty());
        assert!(doc.set_calendar_doc_hidden("  ", true).is_err());
        doc.set_calendar_doc_hidden("doc-a", false).unwrap();
        assert_eq!(
            doc.get_settings().calendar_hidden_docs,
            vec!["doc-b".to_string()]
        );
        doc.set_calendar_doc_hidden("doc-b", false).unwrap();
        assert!(doc.get_settings().calendar_hidden_docs.is_empty());
        assert!(doc.settings_map().get(KEY_CALENDAR_HIDDEN_DOCS).is_none());
        // The list survives a snapshot round trip in order.
        doc.set_calendar_doc_hidden("z", true).unwrap();
        doc.set_calendar_doc_hidden("a", true).unwrap();
        let restored = Doc::load(&doc.save().unwrap()).unwrap();
        assert_eq!(
            restored.get_settings().calendar_hidden_docs,
            vec!["z".to_string(), "a".to_string()]
        );
    }

    #[test]
    fn personal_settings_sync_between_peers() {
        let dek = Dek::generate();
        let a = Doc::new().unwrap();
        let mut b = Doc::new().unwrap();
        let _ = b.drain_events();
        a.set_doc_name(Some("Shared")).unwrap();
        a.set_calendar_doc_hidden("other", true).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &blob).unwrap();
        let s = b.get_settings();
        assert_eq!(s.doc_name.as_deref(), Some("Shared"));
        assert_eq!(s.calendar_hidden_docs, vec!["other".to_string()]);
        assert!(b.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::SettingsChanged {
                doc_name: Some(_),
                ..
            }
        )));
    }

    #[test]
    fn save_load_round_trip_preserves_state() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "persisted").unwrap();
        let bytes = doc.save().unwrap();
        let restored = Doc::load(&bytes).unwrap();
        assert_eq!(restored.get_item(&id).unwrap().text, "persisted");
        assert_eq!(restored.fingerprint(), doc.fingerprint());
    }

    #[test]
    fn pending_export_is_none_when_clean() {
        let mut doc = Doc::new().unwrap();
        doc.mark_persisted();
        let dek = Dek::generate();
        assert!(doc.pending_export(&dek).unwrap().is_none());
    }

    #[test]
    fn two_replicas_converge_via_op_exchange() {
        let dek = Dek::generate();

        // Replica A is the originator and creates the first item.
        let mut a = Doc::new().unwrap();
        let item_a = a.add_item(LIST_INBOX, "from A").unwrap();

        // Replica B starts empty. Real device-2 bootstrap typically
        // uses snapshot, but the convergence guarantee is what we're
        // testing.
        let mut b = Doc::empty();
        let blob_a1 = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.apply_remote(&dek, &blob_a1).unwrap();
        assert!(b.get_item(&item_a).is_some());

        // B mutates concurrently, ships back to A.
        let item_b = b.add_item(LIST_INBOX, "from B").unwrap();
        let blob_b1 = b.pending_export(&dek).unwrap().unwrap();
        b.mark_persisted();
        a.apply_remote(&dek, &blob_b1).unwrap();
        assert!(a.get_item(&item_b).is_some());

        assert_eq!(a.fingerprint(), b.fingerprint());
        assert_open_projection_matches_doc(&a);
        assert_open_projection_matches_doc(&b);
    }

    #[test]
    fn fingerprint_diverges_when_state_diverges() {
        let mut a = Doc::new().unwrap();
        let mut b = Doc::new().unwrap();
        let _ = a.add_item(LIST_INBOX, "A only").unwrap();
        let _ = b.add_item(LIST_INBOX, "B only").unwrap();
        a.mark_persisted();
        b.mark_persisted();
        assert_ne!(a.fingerprint(), b.fingerprint());
    }

    #[test]
    fn fingerprint_diverges_when_order_diverges() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let l = a.add_list("L").unwrap();
        let one = a.add_item(&l, "one").unwrap();
        let two = a.add_item(&l, "two").unwrap();
        let b = sync_fresh_peer(&mut a, &dek);
        assert_eq!(a.fingerprint(), b.fingerprint());

        a.move_item(&one, &l, 1).unwrap();

        assert_eq!(a.open_item_ids(&l), vec![two.clone(), one.clone()]);
        assert_eq!(b.open_item_ids(&l), vec![one, two]);
        assert_ne!(a.fingerprint(), b.fingerprint());
    }

    #[test]
    fn repeated_moves_keep_index_in_sync() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let _a = doc.add_item(&l, "a").unwrap();
        let b = doc.add_item(&l, "b").unwrap();
        let _c = doc.add_item(&l, "c").unwrap();

        for target in [0, 2, 0, 2, 1, 0, 2, 0, 1, 2] {
            doc.move_item(&b, &l, target).unwrap();
            assert_eq!(
                doc.open_item_ids(&l).iter().position(|id| id == &b),
                Some(target)
            );
            assert_open_projection_matches_doc(&doc);
        }
    }

    #[test]
    fn cross_list_move_preserves_identity_and_content() {
        let doc = Doc::new().unwrap();
        let other = doc.add_list("Other").unwrap();
        let id = doc.add_item(LIST_INBOX, "wandering").unwrap();
        set_notes(&doc, &id, "some notes");
        let before = doc.get_item(&id).unwrap();

        doc.move_item(&id, &other, 0).unwrap();
        let after = doc.get_item(&id).unwrap();

        assert_eq!(after.id, before.id);
        assert_eq!(after.text, before.text);
        assert_eq!(after.notes, before.notes);
        assert_eq!(after.created_at, before.created_at);
        assert_eq!(after.list_id, other);
        assert_eq!(doc.open_item_ids(&other), vec![id]);
        assert!(doc.open_item_ids(LIST_INBOX).is_empty());
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn cross_list_move_removes_source_entry_best_effort() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let other = doc.add_list("Other").unwrap();
        let id = doc.add_item(&l, "x").unwrap();
        assert_eq!(doc.order_list(&l).len(), 1);
        doc.move_item(&id, &other, 0).unwrap();
        assert_eq!(doc.order_list(&l).len(), 0, "source order entry cleaned up");
        assert_eq!(doc.order_list(&other).len(), 1);
    }

    #[test]
    fn open_projection_survives_bulk_archive_then_reorder() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let historical = doc
            .add_items_at(&l, &["old 1", "old 2", "old 3"], 0)
            .unwrap();
        let historical_refs: Vec<&str> = historical.iter().map(String::as_str).collect();
        doc.set_items_done(&historical_refs, true).unwrap();

        let open = doc
            .add_items_at(&l, &["current 1", "current 2", "current 3"], 0)
            .unwrap();
        doc.move_item(&open[2], &l, 0).unwrap();

        assert_eq!(
            doc.open_item_ids(&l),
            vec![open[2].clone(), open[0].clone(), open[1].clone()]
        );
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn view_helpers_empty_doc() {
        let doc = Doc::new().unwrap();
        assert_eq!(doc.open_item_ids(LIST_INBOX), Vec::<String>::new());
        assert_eq!(doc.done_item_ids(), Vec::<String>::new());
        assert_eq!(doc.binned_item_ids(), Vec::<String>::new());
    }

    #[test]
    fn open_item_ids_match_order_container() {
        let doc = Doc::new().unwrap();
        let other = doc.add_list("Other").unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        let c = doc.add_item(LIST_INBOX, "c").unwrap();
        // Items in another list must not leak into main's view.
        let _h = doc.add_item(&other, "h").unwrap();
        // Done/binned items must not leak into the open view.
        doc.set_item_done(&b, true).unwrap();
        let d = doc.add_item(LIST_INBOX, "d").unwrap();
        doc.set_item_binned(&d, true).unwrap();

        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![a, c]);
    }

    #[test]
    fn done_item_ids_sorted_by_done_at_desc() {
        let doc = Doc::new().unwrap();
        let other = doc.add_list("Other").unwrap();
        let first = doc.add_item(LIST_INBOX, "first").unwrap();
        let second = doc.add_item(&other, "second").unwrap();
        let third = doc.add_item(LIST_INBOX, "third").unwrap();
        doc.set_item_done(&first, true).unwrap();
        // tiny gap so the millisecond timestamps definitely differ
        std::thread::sleep(std::time::Duration::from_millis(2));
        doc.set_item_done(&second, true).unwrap();
        std::thread::sleep(std::time::Duration::from_millis(2));
        doc.set_item_done(&third, true).unwrap();

        assert_eq!(doc.done_item_ids(), vec![third, second, first]);
    }

    #[test]
    fn binned_item_ids_sorted_by_binned_at_desc() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        doc.set_item_binned(&a, true).unwrap();
        std::thread::sleep(std::time::Duration::from_millis(2));
        doc.set_item_binned(&b, true).unwrap();
        assert_eq!(doc.binned_item_ids(), vec![b, a]);
    }

    #[test]
    fn deleted_list_items_land_binned_under_main() {
        let doc = Doc::new().unwrap();
        let mylist = doc.add_list("Errands").unwrap();
        let id = doc.add_item(&mylist, "x").unwrap();
        doc.delete_list(&mylist, DeleteListMode::ToBin).unwrap();
        // Items are discarded to the bin: gone from every open view,
        // relocated to main, and present in the cross-list bin view.
        assert!(doc.open_item_ids(&mylist).is_empty());
        assert!(doc.open_item_ids(LIST_INBOX).is_empty());
        assert_eq!(doc.get_item(&id).unwrap().list_id, LIST_INBOX);
        assert_eq!(doc.binned_item_ids(), vec![id]);
    }

    #[test]
    fn json_export_includes_builtin_and_user_lists() {
        let doc = Doc::new().unwrap();
        let errands = doc.add_list("Errands").unwrap();

        let export = doc.export_json();

        assert_eq!(export.version, 1);
        assert_eq!(
            export.lists[0],
            ExportList {
                id: LIST_INBOX.to_string(),
                name: INBOX_NAME.to_string(),
                icon: None,
                view: None,
                archived_at: None,
                created_at: None,
                builtin: true,
                parent: None,
            }
        );
        assert_eq!(export.lists[1].id, errands);
        assert_eq!(export.lists[1].name, "Errands");
        assert_eq!(export.lists[1].builtin, false);
        assert!(export.lists[1].created_at.is_some());
    }

    // ---------- the `event` register (`spec/events-plan.md`) ----------

    /// A dated item in a user list, plus two neighbours.
    fn doc_with_dated_item() -> (Doc, String, [String; 3]) {
        let doc = Doc::new().unwrap();
        let list = doc.add_list("Trip").unwrap();
        let a = doc.add_item(&list, "pack").unwrap();
        let b = doc.add_item(&list, "flight out").unwrap();
        let c = doc.add_item(&list, "book hotel").unwrap();
        doc.set_item_when(&b, Some("2026-12-01T09:30")).unwrap();
        let _ = doc.drain_events();
        (doc, list, [a, b, c])
    }

    #[test]
    fn event_flag_is_a_plain_register_that_leaves_the_row_alone() {
        let (doc, list, [a, b, c]) = doc_with_dated_item();
        doc.set_item_event(&b, true).unwrap();
        let view = doc.get_item(&b).unwrap();
        assert!(view.is_event());
        assert!(view.is_open() && view.is_listed());
        assert_eq!(view.list_id, list);
        assert_eq!(
            doc.open_item_ids(&list),
            vec![a.clone(), b.clone(), c.clone()]
        );
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemEventChanged {
                id: b.clone(),
                event: true,
            }]
        );

        // Re-applying is a no-op: no commit, no event.
        doc.set_item_event(&b, true).unwrap();
        assert!(doc.drain_events().is_empty());

        doc.set_item_event(&b, false).unwrap();
        assert!(!doc.get_item(&b).unwrap().is_event());
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemEventChanged {
                id: b.clone(),
                event: false,
            }]
        );
        assert_eq!(doc.open_item_ids(&list), vec![a, b, c]);
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn a_span_past_one_day_is_an_event_whatever_the_flag() {
        let (doc, _list, [a, b, _c]) = doc_with_dated_item();
        let is_event = |id: &str| doc.get_item(id).unwrap().is_event();

        // Timed: under 24 hours is one sitting, even across midnight.
        doc.set_item_duration(&b, Some(23 * 60)).unwrap();
        assert!(!is_event(&b));
        let _ = doc.drain_events();
        doc.set_item_duration(&b, Some(24 * 60)).unwrap();
        assert!(is_event(&b));
        assert_eq!(
            doc.drain_events(),
            vec![
                AppEvent::ItemDurationChanged {
                    id: b.clone(),
                    duration: Some(24 * 60),
                },
                AppEvent::ItemEventChanged {
                    id: b.clone(),
                    event: true,
                },
            ]
        );
        // Unticking cannot make it a task while it spans days.
        doc.set_item_event(&b, false).unwrap();
        assert!(is_event(&b));
        assert!(doc.drain_events().is_empty());
        // Back to one sitting: a task again, the flag never having been set.
        doc.set_item_duration(&b, Some(60)).unwrap();
        assert!(!is_event(&b));
        assert!(doc.drain_events().contains(&AppEvent::ItemEventChanged {
            id: b.clone(),
            event: false,
        }));

        // All-day: one whole day is a task, two are an event.
        doc.set_item_when(&a, Some("2026-12-01")).unwrap();
        doc.set_item_duration(&a, Some(24 * 60)).unwrap();
        assert!(!is_event(&a));
        doc.set_item_duration(&a, Some(2 * 24 * 60)).unwrap();
        assert!(is_event(&a));
        // A flag ticked by hand survives the span shrinking.
        doc.set_item_event(&a, true).unwrap();
        doc.set_item_duration(&a, None).unwrap();
        assert!(is_event(&a));
        // No date, no event, and the length goes with the date.
        doc.set_item_duration(&a, Some(3 * 24 * 60)).unwrap();
        doc.set_item_when(&a, None).unwrap();
        assert!(!is_event(&a));
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn a_change_of_shape_at_exactly_a_day_flips_the_event() {
        let (doc, _list, [_a, b, _c]) = doc_with_dated_item();
        doc.set_item_duration(&b, Some(24 * 60)).unwrap();
        assert!(doc.get_item(&b).unwrap().is_event());
        let _ = doc.drain_events();
        // 24 hours timed is an event; the same length all-day is one day.
        doc.set_item_when(&b, Some("2026-12-01")).unwrap();
        assert!(!doc.get_item(&b).unwrap().is_event());
        assert!(doc.drain_events().contains(&AppEvent::ItemEventChanged {
            id: b.clone(),
            event: false,
        }));
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn a_remote_duration_past_one_day_arrives_as_an_event() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "conference").unwrap();
        a.set_item_when(&id, Some("2026-12-01")).unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);
        let _ = b.drain_events();

        a.set_item_duration(&id, Some(3 * 24 * 60)).unwrap();
        let from_a = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &from_a).unwrap();

        assert!(b.get_item(&id).unwrap().is_event());
        let evs = b.drain_events();
        assert!(
            evs.contains(&AppEvent::ItemEventChanged {
                id: id.clone(),
                event: true,
            }),
            "events: {evs:?}"
        );
        assert_open_projection_matches_doc(&b);
        assert_eq!(a.fingerprint(), b.fingerprint());
    }

    #[test]
    fn event_flag_needs_a_date() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "dinner, date tbc").unwrap();
        assert!(matches!(
            doc.set_item_event(&id, true).unwrap_err(),
            DocError::Invalid(_)
        ));
        assert!(!doc.get_item(&id).unwrap().is_event());
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![id]);
    }

    #[test]
    fn clearing_the_date_clears_the_event_flag() {
        let (doc, _list, [_a, b, _c]) = doc_with_dated_item();
        doc.set_item_event(&b, true).unwrap();
        let _ = doc.drain_events();
        doc.set_item_when(&b, None).unwrap();
        assert!(!doc.get_item(&b).unwrap().is_event());
        let evs = doc.drain_events();
        assert!(
            evs.contains(&AppEvent::ItemEventChanged {
                id: b.clone(),
                event: false,
            }),
            "events: {evs:?}"
        );
        // The flag went with the date: a new date makes a task.
        doc.set_item_when(&b, Some("2026-12-02")).unwrap();
        assert!(!doc.get_item(&b).unwrap().is_event());
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn event_flag_without_a_date_is_inert_after_concurrent_edits() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "dentist").unwrap();
        a.set_item_when(&id, Some("2026-12-01")).unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);

        // A clears the date while B marks it an event.
        a.set_item_when(&id, None).unwrap();
        b.set_item_event(&id, true).unwrap();
        let from_a = a.pending_export(&dek).unwrap().unwrap();
        let from_b = b.pending_export(&dek).unwrap().unwrap();
        a.apply_remote(&dek, &from_b).unwrap();
        b.apply_remote(&dek, &from_a).unwrap();

        for doc in [&a, &b] {
            let view = doc.get_item(&id).unwrap();
            assert!(!view.is_event(), "a flag with no date is no event");
            assert_eq!(doc.open_item_ids(LIST_INBOX), vec![id.clone()]);
            assert_open_projection_matches_doc(doc);
        }
        assert_eq!(a.fingerprint(), b.fingerprint());
    }

    #[test]
    fn done_event_closes_like_any_item() {
        let (doc, list, [a, b, c]) = doc_with_dated_item();
        doc.set_item_event(&b, true).unwrap();
        doc.set_item_done(&b, true).unwrap();
        assert!(doc.done_item_ids().contains(&b));
        assert_eq!(doc.open_item_ids(&list), vec![a.clone(), c.clone()]);
        doc.set_item_done(&b, false).unwrap();
        assert!(doc.get_item(&b).unwrap().is_event());
        assert_eq!(doc.open_item_ids(&list), vec![a, b, c]);
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn json_export_round_trips_the_event_flag() {
        let (doc, _list, [_a, b, _c]) = doc_with_dated_item();
        doc.set_item_event(&b, true).unwrap();
        let export = doc.export_json();
        let exported = export.items.iter().find(|i| i.id == b).unwrap();
        assert!(exported.event);
        let json = serde_json::to_string(&export).unwrap();
        assert_eq!(json.matches("\"event\":true").count(), 1);
        assert!(!json.contains("\"event\":false"), "skipped when false");

        let restored = Doc::new().unwrap();
        restored.import_json(&export).unwrap();
        let events: Vec<ItemView> = restored
            .all_items()
            .into_iter()
            .filter(ItemView::is_event)
            .collect();
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].text, "flight out");
    }

    // ---------- Inbox holds no dated items (`spec/inbox-plan.md`) ----------

    #[test]
    fn a_date_takes_an_inbox_item_out_of_inbox_and_back() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        let c = doc.add_item(LIST_INBOX, "c").unwrap();
        let _ = doc.drain_events();

        doc.set_item_when(&b, Some("2026-12-01")).unwrap();
        let view = doc.get_item(&b).unwrap();
        assert!(view.is_open(), "lifecycle is untouched");
        assert!(!view.is_listed());
        assert_eq!(view.list_id, LIST_INBOX);
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![a.clone(), c.clone()]);
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemWhenChanged {
                when_zone: None,
                id: b.clone(),
                when: Some("2026-12-01".into()),
                open_index: None,
            }]
        );
        // Changing the date keeps it out.
        doc.set_item_when(&b, Some("2026-12-02")).unwrap();
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![a.clone(), c.clone()]);
        let _ = doc.drain_events();

        // Still starrable: it is open work, just not Inbox's.
        doc.add_to_focus(&b, 0).unwrap();
        assert_eq!(doc.focus_view().len(), 1);
        let _ = doc.drain_events();

        // Clearing the date puts it back at its place in the queue.
        doc.set_item_when(&b, None).unwrap();
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![a, b.clone(), c]);
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemWhenChanged {
                when_zone: None,
                id: b,
                when: None,
                open_index: Some(1),
            }]
        );
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn a_dated_item_shows_in_a_user_list_and_hides_when_moved_to_inbox() {
        let (doc, list, [a, b, c]) = doc_with_dated_item();
        assert_eq!(
            doc.open_item_ids(&list),
            vec![a.clone(), b.clone(), c.clone()]
        );

        doc.move_item(&b, LIST_INBOX, 0).unwrap();
        assert_eq!(doc.open_item_ids(&list), vec![a.clone(), c.clone()]);
        assert!(doc.open_item_ids(LIST_INBOX).is_empty());
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemListChanged {
                id: b.clone(),
                list_id: LIST_INBOX.into(),
                open_index: None,
            }]
        );
        assert_open_projection_matches_doc(&doc);

        // Filing it brings it back as a row, where it is put.
        doc.move_item(&b, &list, 1).unwrap();
        assert_eq!(doc.open_item_ids(&list), vec![a, b.clone(), c]);
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemListChanged {
                id: b,
                list_id: list.clone(),
                open_index: Some(1),
            }]
        );
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn deleting_a_list_bins_its_open_items_dated_or_not() {
        let (doc, list, [a, b, _c]) = doc_with_dated_item();
        doc.set_item_event(&b, true).unwrap();
        doc.delete_list(&list, DeleteListMode::ToBin).unwrap();
        assert!(doc.get_item(&a).unwrap().is_binned());
        assert!(doc.get_item(&b).unwrap().is_binned());
        assert!(doc.open_item_ids(LIST_INBOX).is_empty());
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn remote_date_on_an_inbox_item_translates_to_surgical_events() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let first = a.add_item(LIST_INBOX, "first").unwrap();
        let second = a.add_item(LIST_INBOX, "second").unwrap();
        let third = a.add_item(LIST_INBOX, "third").unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);

        let pre = open_state(&b);
        a.set_item_when(&second, Some("2026-12-01")).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.apply_remote(&dek, &blob).unwrap();
        let evs = b.drain_events();
        assert_eq!(
            evs,
            vec![AppEvent::ItemWhenChanged {
                when_zone: None,
                id: second.clone(),
                when: Some("2026-12-01".into()),
                open_index: None,
            }]
        );
        assert_eq!(replay_open_events(&pre, &evs), open_state(&b));
        assert_eq!(
            b.open_item_ids(LIST_INBOX),
            vec![first.clone(), third.clone()]
        );
        assert_open_projection_matches_doc(&b);

        // Cleared remotely: one event, carrying the re-entry position.
        let pre = open_state(&b);
        a.set_item_when(&second, None).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.apply_remote(&dek, &blob).unwrap();
        let evs = b.drain_events();
        assert_eq!(
            evs,
            vec![AppEvent::ItemWhenChanged {
                when_zone: None,
                id: second.clone(),
                when: None,
                open_index: Some(1),
            }]
        );
        assert_eq!(replay_open_events(&pre, &evs), open_state(&b));
        assert_eq!(
            b.open_item_ids(LIST_INBOX),
            vec![first.clone(), second.clone(), third.clone()]
        );
        assert_open_projection_matches_doc(&b);

        // A remote move of a dated item out of Inbox and back.
        let l = a.add_list("L").unwrap();
        a.set_item_when(&second, Some("2026-12-01")).unwrap();
        a.move_item(&second, &l, 0).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.apply_remote(&dek, &blob).unwrap();
        let _ = b.drain_events();
        assert_eq!(b.open_item_ids(&l), vec![second.clone()]);
        assert_eq!(
            b.open_item_ids(LIST_INBOX),
            vec![first.clone(), third.clone()]
        );
        assert_open_projection_matches_doc(&b);

        a.move_item(&second, LIST_INBOX, 0).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &blob).unwrap();
        let _ = b.drain_events();
        assert!(b.open_item_ids(&l).is_empty());
        assert_eq!(b.open_item_ids(LIST_INBOX), vec![first, third]);
        assert_open_projection_matches_doc(&b);
        assert_eq!(a.fingerprint(), b.fingerprint());
    }

    #[test]
    fn undoing_a_date_restores_the_inbox_row() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        let c = doc.add_item(LIST_INBOX, "c").unwrap();
        doc.set_item_when(&b, Some("2026-12-01")).unwrap();
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![a.clone(), c.clone()]);
        assert!(doc.undo().unwrap());
        assert_eq!(
            doc.open_item_ids(LIST_INBOX),
            vec![a.clone(), b.clone(), c.clone()]
        );
        assert_open_projection_matches_doc(&doc);
        assert!(doc.redo().unwrap());
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![a, c]);
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn json_export_includes_notes_and_lifecycle_timestamps() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "buy milk").unwrap();
        set_notes(&doc, &id, "whole milk");
        doc.set_item_done(&id, true).unwrap();
        doc.set_item_binned(&id, true).unwrap();

        let export = doc.export_json();
        let item = export.items.iter().find(|item| item.id == id).unwrap();

        assert_eq!(item.text, "buy milk");
        assert_eq!(item.notes, "whole milk");
        assert_eq!(item.list_id, LIST_INBOX);
        assert!(item.done_at.is_some());
        assert!(item.binned_at.is_some());
    }

    #[test]
    fn move_open_item_uses_visible_target_index() {
        let doc = Doc::new().unwrap();
        let other = doc.add_list("Other").unwrap();
        let hidden = doc.add_item(&other, "hidden").unwrap();
        doc.set_item_done(&hidden, true).unwrap();
        let anchor = doc.add_item(&other, "anchor").unwrap();
        let moved = doc.add_item(LIST_INBOX, "moved").unwrap();

        doc.move_item(&moved, &other, 1).unwrap();

        assert_eq!(doc.open_item_ids(&other), vec![anchor, moved]);
    }

    #[test]
    fn get_list_meta_returns_view() {
        let doc = Doc::new().unwrap();
        // Main has no ListMeta row, so no metadata in the doc —
        // clients render its label themselves.
        assert!(doc.get_list_meta(LIST_INBOX).is_none());
        assert!(doc.get_list_meta("nope").is_none());
    }

    #[test]
    fn apply_remote_rejects_wrong_dek() {
        let dek1 = Dek::generate();
        let dek2 = Dek::generate();
        let a = Doc::new().unwrap();
        let _ = a.add_item(LIST_INBOX, "x").unwrap();
        let blob = a.pending_export(&dek1).unwrap().unwrap();

        let mut b = Doc::empty();
        let err = b.apply_remote(&dek2, &blob).unwrap_err();
        assert!(matches!(err, DocError::Crypto(_)));
    }

    // ---------- stale / duplicate / missing order entries ----------

    /// Concurrent cross-list moves of the same item: both replicas
    /// insert an entry into a different order container; the item's
    /// atomic location register picks one winner and the loser's entry
    /// goes stale. Exactly one visible item, on both replicas.
    #[test]
    fn concurrent_cross_list_moves_converge_to_one_visible_item() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let list_x = a.add_list("X").unwrap();
        let list_y = a.add_list("Y").unwrap();
        let id = a.add_item(LIST_INBOX, "contested").unwrap();
        let seed = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let mut b = Doc::empty();
        b.apply_remote(&dek, &seed).unwrap();

        // Concurrent: A moves it to X, B moves it to Y.
        a.move_item(&id, &list_x, 0).unwrap();
        b.move_item(&id, &list_y, 0).unwrap();
        let blob_a = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let blob_b = b.pending_export(&dek).unwrap().unwrap();
        b.mark_persisted();
        a.apply_remote(&dek, &blob_b).unwrap();
        b.apply_remote(&dek, &blob_a).unwrap();

        assert_eq!(a.fingerprint(), b.fingerprint());
        let winner = a.get_item(&id).unwrap().list_id;
        assert!(winner == list_x || winner == list_y);
        let visible_in = |d: &Doc| {
            [LIST_INBOX, list_x.as_str(), list_y.as_str()]
                .iter()
                .filter(|l| d.open_item_ids(l).contains(&id))
                .count()
        };
        assert_eq!(visible_in(&a), 1, "exactly one visible copy on A");
        assert_eq!(visible_in(&b), 1, "exactly one visible copy on B");
        assert_open_projection_matches_doc(&a);
        assert_open_projection_matches_doc(&b);
    }

    /// Concurrent reorder on one replica and lifecycle change on another
    /// must merge cleanly: the order mov and the lifecycle flip touch
    /// disjoint containers.
    #[test]
    fn concurrent_reorder_and_lifecycle_change_converge() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let l = a.add_list("L").unwrap();
        let ids: Vec<String> = ["a", "b", "c", "d"]
            .iter()
            .map(|t| a.add_item(&l, t).unwrap())
            .collect();
        let seed = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let mut b = Doc::empty();
        b.apply_remote(&dek, &seed).unwrap();

        a.move_item(&ids[3], &l, 0).unwrap();
        b.set_item_done(&ids[1], true).unwrap();
        let blob_a = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let blob_b = b.pending_export(&dek).unwrap().unwrap();
        b.mark_persisted();
        a.apply_remote(&dek, &blob_b).unwrap();
        b.apply_remote(&dek, &blob_a).unwrap();

        assert_eq!(a.fingerprint(), b.fingerprint());
        assert_eq!(
            a.open_item_ids(&l),
            vec![ids[3].clone(), ids[0].clone(), ids[2].clone()]
        );
        assert!(a.get_item(&ids[1]).unwrap().is_done());
        assert_open_projection_matches_doc(&a);
        assert_open_projection_matches_doc(&b);
    }

    /// A hand-crafted stale entry (placement mismatch) must never make
    /// the item visible, and a duplicate entry must not double it.
    #[test]
    fn stale_and_duplicate_entries_are_invisible() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let a = doc.add_item(&l, "a").unwrap();
        let b = doc.add_item(&l, "b").unwrap();

        // Duplicate of a's canonical entry + a stale entry with a bogus
        // placement + an entry for a nonexistent item.
        let a_placement = {
            let guard = doc.item_index.lock().unwrap();
            guard.meta[&a].placement_id.clone()
        };
        let order = doc.order_list(&l);
        order
            .push(
                OrderEntry {
                    item_id: a.clone(),
                    placement_id: a_placement,
                }
                .encode()
                .as_str(),
            )
            .unwrap();
        order
            .push(
                OrderEntry {
                    item_id: b.clone(),
                    placement_id: "bogus".to_string(),
                }
                .encode()
                .as_str(),
            )
            .unwrap();
        order.push("no-such-item:whatever").unwrap();
        doc.inner.commit();
        doc.rebuild_index();

        assert_eq!(doc.open_item_ids(&l), vec![a, b]);
        assert_eq!(doc.order_list(&l).len(), 5);
        assert_open_projection_matches_doc(&doc);
    }

    /// An item whose canonical entry is missing entirely still projects
    /// — appended deterministically after entry-backed items — and
    /// `reconcile` materializes a real entry without changing the
    /// visible order.
    #[test]
    fn missing_entry_falls_back_deterministically_and_reconciles() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let a = doc.add_item(&l, "a").unwrap();
        let b = doc.add_item(&l, "b").unwrap();
        let c = doc.add_item(&l, "c").unwrap();

        // Simulate a lost entry: delete b's canonical entry directly.
        let b_pos = {
            let guard = doc.item_index.lock().unwrap();
            guard.canonical_raw_pos(&l, &b).unwrap()
        };
        doc.order_list(&l).delete(b_pos, 1).unwrap();
        doc.inner.commit();
        doc.rebuild_index();

        // b is not hidden: it lands in the fallback tail (after the
        // entry-backed items, created_at/id order).
        assert_eq!(doc.open_item_ids(&l), vec![a.clone(), c.clone(), b.clone()]);

        // Reads must not have mutated anything.
        assert_eq!(doc.order_list(&l).len(), 2);

        // Reconcile materializes b's entry; visible order unchanged.
        let repairs = doc.reconcile().unwrap();
        assert!(repairs >= 1, "expected at least one repair");
        assert_eq!(doc.order_list(&l).len(), 3);
        assert_eq!(doc.open_item_ids(&l), vec![a, c, b]);
        assert_open_projection_matches_doc(&doc);
        // Second run is a no-op.
        assert_eq!(doc.reconcile().unwrap(), 0);
    }

    #[test]
    fn reconcile_removes_stale_and_duplicate_entries() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let a = doc.add_item(&l, "a").unwrap();
        let a_placement = {
            let guard = doc.item_index.lock().unwrap();
            guard.meta[&a].placement_id.clone()
        };
        let order = doc.order_list(&l);
        order
            .push(
                OrderEntry {
                    item_id: a.clone(),
                    placement_id: a_placement,
                }
                .encode()
                .as_str(),
            )
            .unwrap();
        order.push("ghost:stale").unwrap();
        doc.inner.commit();
        doc.rebuild_index();
        assert_eq!(doc.order_list(&l).len(), 3);

        let repairs = doc.reconcile().unwrap();
        assert_eq!(repairs, 2);
        assert_eq!(doc.order_list(&l).len(), 1);
        assert_eq!(doc.open_item_ids(&l), vec![a]);
        assert_eq!(doc.reconcile().unwrap(), 0);
        assert_open_projection_matches_doc(&doc);
    }

    /// A sweep commit is maintenance, not a user edit: Ctrl-Z after one
    /// reverses the user's last change, never the sweep.
    #[test]
    fn reconcile_commits_are_excluded_from_workspace_undo() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        doc.forget_undo();
        let a = doc.add_item(&l, "a").unwrap();
        // Plant a stale entry outside the undo stack (origin `remote`,
        // as if another device had left it) so the only undoable step
        // is the add.
        doc.order_list(&l).push("ghost:stale").unwrap();
        doc.inner.commit_with(CommitOptions::new().origin("remote"));
        doc.rebuild_index();
        assert_eq!(doc.order_list(&l).len(), 2);

        assert_eq!(doc.reconcile().unwrap(), 1);
        assert_eq!(doc.order_list(&l).len(), 1);

        // Were the sweep on the stack, this undo would resurrect the
        // ghost and leave `a` in place.
        assert!(doc.undo().unwrap());
        assert!(doc.get_item(&a).is_none());
        assert_eq!(doc.order_list(&l).len(), 0);
        assert!(!doc.can_undo());
    }

    /// The aged sweep drops a long-closed item's entry without moving
    /// anything visible, the list keeps its O(open) fast path (a closed
    /// entry-less item is not an open-tail member), later passes never
    /// resurrect the entry, and a reopen lands at the fallback tail
    /// until the next pass gives it a real entry there.
    #[test]
    fn reconcile_sweep_removes_old_closed_entries_and_keeps_fast_path() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let a = doc.add_item(&l, "a").unwrap();
        let b = doc.add_item(&l, "b").unwrap();
        let c = doc.add_item(&l, "c").unwrap();
        doc.set_item_done(&b, true).unwrap();
        assert_eq!(doc.order_list(&l).len(), 3);
        assert_open_projection_matches_doc(&doc);

        // Cutoff in the past: nothing has been closed long enough. The
        // structural pass never sweeps at all.
        assert_eq!(doc.reconcile_with(Some(0)).unwrap(), 0);
        assert_eq!(doc.reconcile().unwrap(), 0);
        assert_eq!(doc.order_list(&l).len(), 3);

        let future = now_millis() + 60_000;
        assert_eq!(doc.reconcile_with(Some(future)).unwrap(), 1);
        assert_eq!(doc.order_list(&l).len(), 2);
        assert_eq!(doc.open_item_ids(&l), vec![a.clone(), c.clone()]);
        assert_open_projection_matches_doc(&doc);
        {
            let guard = doc.item_index.lock().unwrap();
            assert!(guard.members[&l].contains(&b), "still located there");
            assert!(
                guard.tail_is_empty(&l),
                "a swept closed item must not demote the list to the walk path"
            );
        }
        assert_eq!(doc.reconcile_with(Some(future)).unwrap(), 0);
        assert_eq!(
            doc.reconcile().unwrap(),
            0,
            "closed tail items are not materialized"
        );

        doc.set_item_done(&b, false).unwrap();
        assert_eq!(doc.open_item_ids(&l), vec![a.clone(), c.clone(), b.clone()]);
        assert_open_projection_matches_doc(&doc);
        {
            let guard = doc.item_index.lock().unwrap();
            assert!(!guard.tail_is_empty(&l), "reopened item sits in the tail");
        }
        assert_eq!(doc.reconcile().unwrap(), 1);
        assert_eq!(doc.order_list(&l).len(), 3);
        assert_eq!(doc.open_item_ids(&l), vec![a, c, b]);
        assert_open_projection_matches_doc(&doc);
        assert!(doc.item_index.lock().unwrap().tail_is_empty(&l));
    }

    /// Binned items age by `binned_at`; a swept item can still be
    /// restored (tail), re-binned and hard-deleted.
    #[test]
    fn reconcile_sweep_covers_binned_and_hard_delete_tolerates_it() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let a = doc.add_item(&l, "a").unwrap();
        let b = doc.add_item(&l, "b").unwrap();
        doc.set_item_binned(&b, true).unwrap();
        let future = now_millis() + 60_000;
        assert_eq!(doc.reconcile_with(Some(future)).unwrap(), 1);
        assert_eq!(doc.order_list(&l).len(), 1);
        assert_open_projection_matches_doc(&doc);

        doc.set_item_binned(&b, false).unwrap();
        assert_eq!(doc.open_item_ids(&l), vec![a.clone(), b.clone()]);
        assert_open_projection_matches_doc(&doc);

        doc.set_item_binned(&b, true).unwrap();
        doc.delete_binned(&b).unwrap();
        assert!(doc.get_item(&b).is_none());
        assert_eq!(doc.open_item_ids(&l), vec![a]);
        assert_open_projection_matches_doc(&doc);
    }

    /// A sweep on one device racing a reopen on another converges on
    /// both: the item is open, at the fallback tail, same fingerprint.
    #[test]
    fn concurrent_sweep_and_reopen_converge() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let l = a.add_list("L").unwrap();
        let x = a.add_item(&l, "x").unwrap();
        let y = a.add_item(&l, "y").unwrap();
        let z = a.add_item(&l, "z").unwrap();
        a.set_item_done(&y, true).unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);

        assert_eq!(a.reconcile_with(Some(now_millis() + 60_000)).unwrap(), 1);
        b.set_item_done(&y, false).unwrap();
        exchange(&mut a, &mut b, &dek);

        let want = vec![x, z, y];
        assert_eq!(a.open_item_ids(&l), want);
        assert_eq!(b.open_item_ids(&l), want);
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert_open_projection_matches_doc(&a);
        assert_open_projection_matches_doc(&b);
        // Either side's next structural pass gives it a real entry; the
        // other converges onto it with nothing visible moving.
        assert_eq!(b.reconcile().unwrap(), 1);
        exchange(&mut a, &mut b, &dek);
        assert_eq!(a.open_item_ids(&l), want);
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert_open_projection_matches_doc(&a);
    }

    // ---------- AppEvent tests ----------

    #[test]
    fn local_add_item_emits_item_added() {
        let doc = Doc::new().unwrap();
        let _ = doc.drain_events();
        let id = doc.add_item(LIST_INBOX, "milk").unwrap();
        let evs = doc.drain_events();
        assert_eq!(evs.len(), 1);
        match &evs[0] {
            AppEvent::ItemAdded {
                id: eid,
                list_id,
                text,
                done_at,
                binned_at,
                open_index,
                ..
            } => {
                assert_eq!(eid, &id);
                assert_eq!(list_id, LIST_INBOX);
                assert_eq!(text, "milk");
                assert!(done_at.is_none());
                assert!(binned_at.is_none());
                assert_eq!(*open_index, Some(0));
            }
            other => panic!("expected ItemAdded, got {other:?}"),
        }
    }

    #[test]
    fn local_edit_text_emits_text_changed() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "old").unwrap();
        let _ = doc.drain_events();
        doc.edit_item_text(&id, "new").unwrap();
        let evs = doc.drain_events();
        assert!(matches!(
            evs.as_slice(),
            [AppEvent::ItemTextChanged { id: eid, text }] if eid == &id && text == "new"
        ));
    }

    #[test]
    fn local_set_done_emits_lifecycle_changed_with_timestamps() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "task").unwrap();
        let _ = doc.drain_events();
        doc.set_item_done(&id, true).unwrap();
        let evs = doc.drain_events();
        match evs.as_slice() {
            [
                AppEvent::ItemLifecycleChanged {
                    id: eid,
                    done_at,
                    binned_at,
                    open_index,
                    ..
                },
            ] => {
                assert_eq!(eid, &id);
                assert!(done_at.is_some());
                assert!(binned_at.is_none());
                assert_eq!(*open_index, None, "done item leaves the open projection");
            }
            other => panic!("unexpected events: {other:?}"),
        }
    }

    #[test]
    fn local_set_binned_preserves_done_in_event() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "task").unwrap();
        doc.set_item_done(&id, true).unwrap();
        let _ = doc.drain_events();
        doc.set_item_binned(&id, true).unwrap();
        let evs = doc.drain_events();
        match evs.as_slice() {
            [
                AppEvent::ItemLifecycleChanged {
                    id: eid,
                    done_at,
                    binned_at,
                    open_index,
                    ..
                },
            ] => {
                assert_eq!(eid, &id);
                assert!(done_at.is_some(), "done state must be preserved");
                assert!(binned_at.is_some());
                assert_eq!(*open_index, None);
            }
            other => panic!("unexpected events: {other:?}"),
        }
    }

    #[test]
    fn local_cross_list_move_emits_list_changed_with_open_index() {
        let doc = Doc::new().unwrap();
        let other = doc.add_list("Other").unwrap();
        let anchor = doc.add_item(&other, "anchor").unwrap();
        let moved = doc.add_item(LIST_INBOX, "moved").unwrap();
        let _ = doc.drain_events();

        doc.move_item(&moved, &other, 1).unwrap();

        let evs = doc.drain_events();
        match evs.as_slice() {
            [
                AppEvent::ItemListChanged {
                    id,
                    list_id,
                    open_index,
                },
            ] => {
                assert_eq!(id, &moved);
                assert_eq!(list_id, &other);
                assert_eq!(*open_index, Some(1));
            }
            other_evs => panic!("expected one ItemListChanged, got {other_evs:?}"),
        }
        assert_eq!(doc.open_item_ids(&other), vec![anchor, moved]);
    }

    #[test]
    fn local_delete_list_bins_items_and_emits_remove() {
        let doc = Doc::new().unwrap();
        let other = doc.add_list("Other").unwrap();
        let id = doc.add_item(&other, "in other").unwrap();
        let _ = doc.drain_events();
        doc.delete_list(&other, DeleteListMode::ToBin).unwrap();
        let evs = doc.drain_events();
        // The item is relocated to `inbox` (ItemListChanged) and binned
        // (ItemLifecycleChanged, so it drops out of the open projection),
        // then the list is removed (ListRemoved).
        let mut saw_reassign = false;
        let mut saw_binned = false;
        let mut saw_removed = false;
        for ev in &evs {
            match ev {
                AppEvent::ItemListChanged {
                    id: eid,
                    list_id,
                    open_index,
                } => {
                    assert_eq!(eid, &id);
                    assert_eq!(list_id, LIST_INBOX);
                    assert_eq!(*open_index, None, "binned item is not in a open view");
                    saw_reassign = true;
                }
                AppEvent::ItemLifecycleChanged {
                    id: eid, binned_at, ..
                } => {
                    assert_eq!(eid, &id);
                    assert!(binned_at.is_some(), "item is binned");
                    saw_binned = true;
                }
                AppEvent::ListRemoved { id: lid } => {
                    assert_eq!(lid, &other);
                    saw_removed = true;
                }
                _ => {}
            }
        }
        assert!(saw_reassign && saw_binned && saw_removed, "events: {evs:?}");
    }

    /// Seed a peer doc `b` with `a`'s current state, mark `a` pushed,
    /// and drain both event queues so the next frame's events are the
    /// only thing under test.
    fn sync_fresh_peer(a: &mut Doc, dek: &Dek) -> Doc {
        let blob = a.pending_export(dek).unwrap().expect("seed blob");
        a.mark_persisted();
        let mut b = Doc::empty();
        b.apply_remote(dek, &blob).unwrap();
        let _ = a.drain_events();
        let _ = b.drain_events();
        b
    }

    #[test]
    fn remote_lifecycle_change_translates_to_one_surgical_event() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let first = a.add_item(LIST_INBOX, "first").unwrap();
        let _second = a.add_item(LIST_INBOX, "second").unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);

        a.set_item_done(&first, true).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &blob).unwrap();

        // Exactly one precise event — a fallback resync would instead
        // emit a FullResync control signal.
        let evs = b.drain_events();
        match evs.as_slice() {
            [
                AppEvent::ItemLifecycleChanged {
                    id,
                    done_at,
                    binned_at,
                    open_index,
                    ..
                },
            ] => {
                assert_eq!(id, &first);
                assert!(done_at.is_some());
                assert!(binned_at.is_none());
                assert_eq!(*open_index, None);
            }
            other => panic!("expected surgical ItemLifecycleChanged, got {other:?}"),
        }
        assert_open_projection_matches_doc(&b);
        assert_eq!(a.fingerprint(), b.fingerprint());
    }

    #[test]
    fn remote_move_translates_to_item_moved_with_open_index() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let l = a.add_list("L").unwrap();
        let _first = a.add_item(&l, "first").unwrap();
        let _second = a.add_item(&l, "second").unwrap();
        let third = a.add_item(&l, "third").unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);

        a.move_item(&third, &l, 0).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &blob).unwrap();

        let evs = b.drain_events();
        match evs.as_slice() {
            [AppEvent::ItemMoved { id, open_index }] => {
                assert_eq!(id, &third);
                assert_eq!(*open_index, Some(0));
            }
            other => panic!("expected surgical ItemMoved, got {other:?}"),
        }
        assert_open_projection_matches_doc(&b);
        assert_eq!(b.open_item_ids(&l)[0], third);
        assert_eq!(a.fingerprint(), b.fingerprint());
    }

    /// Replay a frame's emitted events the way the JS store does:
    /// naive per-list arrays, remove-then-insert at `open_index`,
    /// applied in emission order. This is the contract the translator
    /// must satisfy — the Rust-internal projection and Loro fingerprint
    /// can be correct while the *emitted events* fail to converge on
    /// the consumer.
    fn replay_open_events(
        pre: &HashMap<String, Vec<String>>,
        evs: &[AppEvent],
    ) -> HashMap<String, Vec<String>> {
        let mut open = pre.clone();
        let remove_everywhere = |open: &mut HashMap<String, Vec<String>>, id: &str| {
            for arr in open.values_mut() {
                arr.retain(|x| x != id);
            }
        };
        let insert_at =
            |open: &mut HashMap<String, Vec<String>>, list: &str, id: &str, at: usize| {
                let arr = open.entry(list.to_string()).or_default();
                arr.insert(at.min(arr.len()), id.to_string());
            };
        for ev in evs {
            match ev {
                AppEvent::ItemAdded {
                    id,
                    list_id,
                    open_index,
                    ..
                } => {
                    remove_everywhere(&mut open, id);
                    if let Some(li) = open_index {
                        insert_at(&mut open, list_id, id, *li);
                    }
                }
                AppEvent::ItemMoved { id, open_index } => {
                    if let Some(li) = open_index {
                        // The store knows the item's list; the test
                        // replayer finds it by membership.
                        let list = open
                            .iter()
                            .find(|(_, arr)| arr.iter().any(|x| x == id))
                            .map(|(l, _)| l.clone());
                        if let Some(list) = list {
                            remove_everywhere(&mut open, id);
                            insert_at(&mut open, &list, id, *li);
                        }
                    }
                }
                AppEvent::ItemListChanged {
                    id,
                    list_id,
                    open_index,
                } => {
                    // Store semantics: a open item moves lists — remove
                    // from the old array and insert into the new one at
                    // `open_index`, *appending* when absent. A hidden
                    // item only changes its list field.
                    let was_open = open.values().any(|arr| arr.iter().any(|x| x == id));
                    remove_everywhere(&mut open, id);
                    if was_open {
                        let at = open_index.unwrap_or(usize::MAX);
                        insert_at(&mut open, list_id, id, at);
                    }
                }
                AppEvent::ItemLifecycleChanged { id, open_index, .. } => {
                    // A lifecycle event either hides the item (None) or
                    // re-inserts it at its list position. The replayer
                    // needs the list; the store reads it off its item
                    // mirror, the test gets it from the final doc — so
                    // lifecycle re-entries are handled by the caller
                    // passing docs whose lists are stable. For pure
                    // reorder/move tests this arm only hides.
                    if open_index.is_none() {
                        remove_everywhere(&mut open, id);
                    }
                }
                AppEvent::ItemWhenChanged { id, open_index, .. } => match open_index {
                    // Back into an Open array: the one it is already
                    // in, else Inbox's (only an Inbox item re-enters
                    // by its date).
                    Some(at) => {
                        let list = open
                            .iter()
                            .find(|(_, arr)| arr.iter().any(|x| x == id))
                            .map_or(LIST_INBOX.to_string(), |(l, _)| l.clone());
                        remove_everywhere(&mut open, id);
                        insert_at(&mut open, &list, id, *at);
                    }
                    // The store drops an Inbox item that gained a date.
                    None => {
                        if let Some(arr) = open.get_mut(LIST_INBOX) {
                            arr.retain(|x| x != id);
                        }
                    }
                },
                AppEvent::ItemRemoved { id } => remove_everywhere(&mut open, id),
                _ => {}
            }
        }
        open.retain(|_, arr| !arr.is_empty());
        open
    }

    fn open_state(doc: &Doc) -> HashMap<String, Vec<String>> {
        let guard = doc.item_index.lock().unwrap();
        guard.open_by_list.clone()
    }

    #[test]
    fn remote_multi_item_move_down_converges_on_consumer() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let l = a.add_list("L").unwrap();
        let ids: Vec<String> = ["a", "b", "c", "d", "e"]
            .iter()
            .map(|t| a.add_item(&l, t).unwrap())
            .collect();
        let mut b = sync_fresh_peer(&mut a, &dek);

        // Select the top two (a, b) and drag them below d — the exact op
        // sequence `planReorderMoves` emits for a two-item downward move:
        // move b to open index 3, then a to open index 2. Final order:
        // [c, d, a, b, e].
        let pre_open = open_state(&b);
        a.move_item(&ids[1], &l, 3).unwrap();
        a.move_item(&ids[0], &l, 2).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &blob).unwrap();

        let evs = b.drain_events();
        let expected = vec![
            ids[2].clone(),
            ids[3].clone(),
            ids[0].clone(),
            ids[1].clone(),
            ids[4].clone(),
        ];
        assert_eq!(a.open_item_ids(&l), expected);
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert_open_projection_matches_doc(&b);
        assert!(
            !evs.contains(&AppEvent::FullResync),
            "expected surgical events, got a resync: {evs:?}"
        );
        assert_eq!(
            replay_open_events(&pre_open, &evs)
                .get(&l)
                .cloned()
                .unwrap_or_default(),
            expected,
            "emitted events interleave on the consumer; got {evs:?}"
        );
    }

    /// A remote list delete strands an item this peer moved into the
    /// list concurrently, in a frame that also edits the item's text:
    /// the item folds into Inbox with no location change of its own.
    /// The consumer must see it leave the deleted list (here via the
    /// rebuild's resync), not keep it there because the item was dirty
    /// for an unrelated key.
    #[test]
    fn remote_delete_strands_item_with_other_dirty_keys_on_consumer() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let x = a.add_list("X").unwrap();
        let i = a.add_item(LIST_INBOX, "i").unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);
        a.move_item(&i, &x, 0).unwrap();
        a.mark_persisted();
        let _ = a.drain_events();

        b.delete_list(&x, DeleteListMode::ToBin).unwrap();
        b.edit_item_text(&i, "edited").unwrap();
        let pre_open = open_state(&a);
        let blob = b.pending_export(&dek).unwrap().unwrap();
        a.apply_remote(&dek, &blob).unwrap();

        let evs = a.drain_events();
        assert_eq!(a.get_item(&i).unwrap().list_id, LIST_INBOX);
        assert_eq!(a.open_item_ids(LIST_INBOX), vec![i.clone()]);
        assert_open_projection_matches_doc(&a);
        let consumer = if evs.contains(&AppEvent::FullResync) {
            open_state(&a)
        } else {
            replay_open_events(&pre_open, &evs)
        };
        assert_eq!(consumer, open_state(&a), "consumer drifted; got {evs:?}");
    }

    #[test]
    fn remote_multi_item_move_up_converges_on_consumer() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let l = a.add_list("L").unwrap();
        let ids: Vec<String> = ["a", "b", "c", "d", "e"]
            .iter()
            .map(|t| a.add_item(&l, t).unwrap())
            .collect();
        let mut b = sync_fresh_peer(&mut a, &dek);

        // Select c, d and drag them to the top — `planReorderMoves`
        // emits move c to 0, then d to 1. Final order: [c, d, a, b, e].
        let pre_open = open_state(&b);
        a.move_item(&ids[2], &l, 0).unwrap();
        a.move_item(&ids[3], &l, 1).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &blob).unwrap();

        let evs = b.drain_events();
        let expected = vec![
            ids[2].clone(),
            ids[3].clone(),
            ids[0].clone(),
            ids[1].clone(),
            ids[4].clone(),
        ];
        assert_eq!(a.open_item_ids(&l), expected);
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert_open_projection_matches_doc(&b);
        assert!(
            !evs.contains(&AppEvent::FullResync),
            "expected surgical events, got a resync: {evs:?}"
        );
        assert_eq!(
            replay_open_events(&pre_open, &evs)
                .get(&l)
                .cloned()
                .unwrap_or_default(),
            expected,
            "emitted events interleave on the consumer; got {evs:?}"
        );
    }

    #[test]
    fn remote_discontiguous_multi_move_converges_on_consumer() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let l = a.add_list("L").unwrap();
        let ids: Vec<String> = ["a", "b", "c", "d", "e", "f"]
            .iter()
            .map(|t| a.add_item(&l, t).unwrap())
            .collect();
        let mut b = sync_fresh_peer(&mut a, &dek);

        // Discontiguous selection {a, c} dragged down to sit before f:
        // move a below e, then c below e. Exercises a non-adjacent widen.
        let pre_open = open_state(&b);
        a.move_item(&ids[0], &l, 3).unwrap();
        a.move_item(&ids[2], &l, 4).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &blob).unwrap();

        let evs = b.drain_events();
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert_open_projection_matches_doc(&b);
        assert!(
            !evs.contains(&AppEvent::FullResync),
            "expected surgical events, got a resync: {evs:?}"
        );
        assert_eq!(
            replay_open_events(&pre_open, &evs)
                .get(&l)
                .cloned()
                .unwrap_or_default(),
            a.open_item_ids(&l),
            "emitted events interleave on the consumer; got {evs:?}"
        );
    }

    /// Two items changing lists in one frame is surgical in the v2
    /// schema (cross-list moves are ordinary register writes + entry
    /// ops), where v1 had to fall back to a whole-doc resync.
    #[test]
    fn remote_cross_list_multi_move_is_surgical_and_converges() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let other = a.add_list("Other").unwrap();
        let m0 = a.add_item(LIST_INBOX, "m0").unwrap();
        let m1 = a.add_item(LIST_INBOX, "m1").unwrap();
        let _o0 = a.add_item(&other, "o0").unwrap();
        let _o1 = a.add_item(&other, "o1").unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);

        let pre_open = open_state(&b);
        a.move_item(&m0, &other, 1).unwrap();
        a.move_item(&m1, &other, 2).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &blob).unwrap();

        let evs = b.drain_events();
        assert!(
            !evs.contains(&AppEvent::FullResync),
            "expected surgical events, got a resync: {evs:?}"
        );
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert_open_projection_matches_doc(&b);
        assert_eq!(a.open_item_ids(&other), b.open_item_ids(&other));
        assert_eq!(a.open_item_ids(LIST_INBOX), b.open_item_ids(LIST_INBOX));
        let replayed = replay_open_events(&pre_open, &evs);
        assert_eq!(
            replayed.get(other.as_str()).cloned().unwrap_or_default(),
            b.open_item_ids(&other)
        );
        assert_eq!(
            replayed.get(LIST_INBOX).cloned().unwrap_or_default(),
            b.open_item_ids(LIST_INBOX)
        );
    }

    #[test]
    fn remote_delete_translates_to_item_removed() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let victim = a.add_item(LIST_INBOX, "victim").unwrap();
        let _keeper = a.add_item(LIST_INBOX, "keeper").unwrap();
        a.set_item_binned(&victim, true).unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);

        a.delete_binned(&victim).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &blob).unwrap();

        let evs = b.drain_events();
        assert!(
            matches!(evs.as_slice(), [AppEvent::ItemRemoved { id }] if id == &victim),
            "expected surgical ItemRemoved, got {evs:?}"
        );
        assert_open_projection_matches_doc(&b);
        assert_eq!(a.fingerprint(), b.fingerprint());
    }

    #[test]
    fn remote_cross_list_move_translates_to_list_changed() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let other = a.add_list("Other").unwrap();
        let roamer = a.add_item(LIST_INBOX, "roamer").unwrap();
        let _anchor1 = a.add_item(&other, "anchor1").unwrap();
        let _anchor2 = a.add_item(&other, "anchor2").unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);

        a.move_item(&roamer, &other, 1).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &blob).unwrap();

        let evs = b.drain_events();
        // Leave-signal first (consumer moves the item to the target
        // list, appended), then the positional correction.
        match evs.as_slice() {
            [
                AppEvent::ItemListChanged {
                    id: lid,
                    list_id,
                    open_index: li1,
                },
                AppEvent::ItemMoved {
                    id: mid,
                    open_index: li2,
                },
            ] => {
                assert_eq!(lid, &roamer);
                assert_eq!(mid, &roamer);
                assert_eq!(list_id, &other);
                assert_eq!(*li1, None, "leave-signal carries no position");
                assert_eq!(*li2, Some(1));
            }
            other_evs => panic!("expected ItemListChanged + ItemMoved, got {other_evs:?}"),
        }
        assert_open_projection_matches_doc(&b);
        assert_eq!(b.open_item_ids(&other)[1], roamer);
        assert_eq!(a.fingerprint(), b.fingerprint());
    }

    #[test]
    fn remote_bulk_frame_falls_back_and_converges() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let texts: Vec<String> = (0..100).map(|i| format!("bulk {i}")).collect();
        let refs: Vec<&str> = texts.iter().map(String::as_str).collect();
        let ids = a.add_items_at(LIST_INBOX, &refs, 0).unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);

        // 100 dirty items in one frame → over DIFF_TRANSLATE_MAX_DIRTY.
        let id_refs: Vec<&str> = ids.iter().map(String::as_str).collect();
        a.set_items_done(&id_refs, true).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &blob).unwrap();

        let evs = b.drain_events();
        assert_eq!(evs, vec![AppEvent::FullResync]);
        assert_open_projection_matches_doc(&b);
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert!(b.open_item_ids(LIST_INBOX).is_empty());
    }

    #[test]
    fn apply_remote_emits_item_added_for_peer_inserts() {
        let dek = Dek::generate();
        let a = Doc::new().unwrap();
        let item_id = a.add_item(LIST_INBOX, "from peer").unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();

        let mut b = Doc::empty();
        let _ = b.drain_events();
        b.apply_remote(&dek, &blob).unwrap();
        let evs = b.drain_events();

        // Should include ItemAdded for the peer item. Main has no
        // ListMeta row, so no ListAdded is emitted for it.
        assert!(
            !evs.iter()
                .any(|e| matches!(e, AppEvent::ListAdded { id, .. } if id == LIST_INBOX)),
            "main is virtual; no ListAdded should be emitted: {evs:?}"
        );
        assert!(
            evs.iter()
                .any(|e| matches!(e, AppEvent::ItemAdded { id, .. } if id == &item_id)),
            "expected ItemAdded for peer item: {evs:?}"
        );
    }

    #[test]
    fn apply_remote_emits_text_changed_for_peer_edits() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "old").unwrap();
        let setup_blob = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();

        let mut b = Doc::empty();
        b.apply_remote(&dek, &setup_blob).unwrap();
        let _ = b.drain_events();

        a.edit_item_text(&id, "new").unwrap();
        let edit_blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &edit_blob).unwrap();
        let evs = b.drain_events();
        assert!(
            evs.iter()
                .any(|e| matches!(e, AppEvent::ItemTextChanged { id: eid, text } if eid == &id && text == "new")),
            "expected ItemTextChanged in {evs:?}"
        );
    }

    #[test]
    fn apply_remote_batch_emits_final_state_once_for_multi_blob_catchup() {
        let dek = Dek::generate();
        let mut src = Doc::new().unwrap();
        let id = src.add_item(LIST_INBOX, "old").unwrap();
        let setup_blob = src.pending_export(&dek).unwrap().unwrap();
        src.mark_persisted();

        src.edit_item_text(&id, "new").unwrap();
        let edit_blob = src.pending_export(&dek).unwrap().unwrap();

        let mut dst = Doc::empty();
        let _ = dst.drain_events();
        dst.apply_remote_batch(&dek, [&setup_blob, &edit_blob])
            .unwrap();
        let evs = dst.drain_events();

        assert!(
            evs.iter().any(
                |e| matches!(e, AppEvent::ItemAdded { id: eid, text, .. } if eid == &id && text == "new")
            ),
            "expected final ItemAdded for {id} in {evs:?}"
        );
        assert!(
            !evs.iter()
                .any(|e| matches!(e, AppEvent::ItemTextChanged { id: eid, .. } if eid == &id)),
            "batch catch-up should emit final-state delta, not intermediate edit churn: {evs:?}"
        );
        assert_eq!(dst.fingerprint(), src.fingerprint());
    }

    /// An imported blob whose ops are still waiting on a dependency
    /// has applied nothing. The capture cursor must not move over ops
    /// the doc does not hold, least of all the device's own: local work
    /// written next under those ids would read as already saved.
    #[test]
    fn a_pending_import_does_not_move_the_capture_cursor_past_the_oplog() {
        const PEER: u64 = 7;
        let dek = Dek::generate();
        let a = Doc::new_with_peer(PEER).unwrap();
        a.add_item(LIST_INBOX, "one").unwrap();
        let v1 = a.oplog_vv();
        a.add_item(LIST_INBOX, "two").unwrap();
        let v2 = a.oplog_vv();
        // The second item's ops alone: they need the first's.
        let later = a.delta_blob_between(&dek, &v1, &v2).unwrap();

        let mut b = Doc::empty_with_peer(PEER).unwrap();
        b.apply_remote(&dek, &later).unwrap();
        assert!(b.oplog_vv().is_empty(), "nothing applied yet");
        assert!(!b.has_uncaptured_ops());
        assert!(b.oplog_vv().includes_vv(b.last_persisted_vv()));

        // Its own work, under op ids the pending blob also names.
        b.add_item(LIST_INBOX, "mine").unwrap();
        assert!(b.has_uncaptured_ops(), "local work must still be saved");
        assert!(b.pending_export(&dek).unwrap().is_some());

        // Another peer's ops arriving never count as local work.
        let other = Doc::new_with_peer(8).unwrap();
        other.add_item(LIST_INBOX, "theirs").unwrap();
        let mut c = Doc::empty_with_peer(PEER).unwrap();
        c.apply_remote(&dek, &other.snapshot_blob(&dek).unwrap())
            .unwrap();
        assert!(!c.has_uncaptured_ops());
    }

    #[test]
    fn delta_blob_between_covers_exactly_the_requested_range() {
        // Full snapshot at v1, delta over (v1, v2], and an op past v2
        // that must stay out. A fresh peer importing [full, delta]
        // lands exactly at v2.
        let dek = Dek::generate();
        let a = Doc::new().unwrap();
        a.add_item(LIST_INBOX, "one").unwrap();
        let v1 = VersionVector::decode(&a.oplog_vv_bytes()).unwrap();
        let full = a.snapshot_blob_at(&dek, &v1).unwrap();

        a.add_item(LIST_INBOX, "two").unwrap();
        let v2 = VersionVector::decode(&a.oplog_vv_bytes()).unwrap();
        let unsent = a.add_item(LIST_INBOX, "three").unwrap();

        let delta = a.delta_blob_between(&dek, &v1, &v2).unwrap();

        let mut b = Doc::empty();
        let imported = b.apply_remote_batch(&dek, [&full, &delta]).unwrap();
        assert!(imported.includes_vv(&v2), "delta must declare up to v2");
        let texts: Vec<String> = b
            .items_in_list(LIST_INBOX, false)
            .into_iter()
            .map(|i| i.text)
            .collect();
        assert!(texts.contains(&"one".to_string()));
        assert!(texts.contains(&"two".to_string()));
        assert!(
            b.get_item(&unsent).is_none(),
            "op past `to` leaked into the delta"
        );

        // Same state as a full snapshot taken at v2.
        let mut c = Doc::empty();
        c.apply_remote(&dek, &a.snapshot_blob_at(&dek, &v2).unwrap())
            .unwrap();
        assert_eq!(b.fingerprint(), c.fingerprint());

        // A base the target doesn't include is refused.
        assert!(a.delta_blob_between(&dek, &v2, &v1).is_err());
    }

    #[test]
    fn snapshot_then_multiple_trailing_deltas_converge_on_fresh_peer() {
        // Mirrors the e2e bootstrap: a producer captures N ops one at a
        // time (pending_export + mark_persisted, the capture-cursor model),
        // a full snapshot is taken mid-stream, then more ops are
        // captured. A fresh peer applies the snapshot followed by the
        // trailing per-op deltas as a batch and must converge.
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        a.mark_persisted(); // cursor at the seed, like Doc.create() on web

        // Five captured ops, one delta each.
        for i in 0..5 {
            a.add_item(LIST_INBOX, &format!("item {i}")).unwrap();
            let _ = a.pending_export(&dek).unwrap().unwrap();
            a.mark_persisted();
        }
        // Snapshot taken here (frontier = 5 items).
        let snapshot = a.snapshot_blob(&dek).unwrap();

        // Three more captured ops, one delta each.
        let mut trailing = Vec::new();
        for i in 5..8 {
            a.add_item(LIST_INBOX, &format!("item {i}")).unwrap();
            trailing.push(a.pending_export(&dek).unwrap().unwrap());
            a.mark_persisted();
        }

        // Fresh peer: snapshot, then the trailing deltas as a batch.
        let mut b = Doc::empty();
        b.apply_remote(&dek, &snapshot).unwrap();
        b.apply_remote_batch(&dek, trailing.iter()).unwrap();

        assert_eq!(b.fingerprint(), a.fingerprint());
        let texts: Vec<String> = b
            .items_in_list(LIST_INBOX, false)
            .into_iter()
            .map(|it| it.text)
            .collect();
        assert_eq!(
            texts.len(),
            8,
            "expected all 8 items on the peer, got {texts:?}"
        );
    }

    #[test]
    fn add_item_at_inserts_at_target_position() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let a = doc.add_item(&l, "a").unwrap();
        let b = doc.add_item(&l, "b").unwrap();
        let c = doc.add_item(&l, "c").unwrap();
        let mid = doc.add_item_at(&l, "mid", 1).unwrap();
        assert_eq!(doc.open_item_ids(&l), vec![a, mid, b, c]);
    }

    #[test]
    fn add_item_at_appends_when_target_past_end() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item_at(LIST_INBOX, "b", 99).unwrap();
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![a, b]);
    }

    #[test]
    fn add_item_at_skips_other_lists_and_non_open_when_counting() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let other = doc.add_list("Other").unwrap();
        let a = doc.add_item(&l, "a").unwrap();
        let _hidden = doc.add_item(&other, "hidden").unwrap();
        let b = doc.add_item(&l, "b").unwrap();
        let done = doc.add_item(&l, "done").unwrap();
        doc.set_item_done(&done, true).unwrap();
        // Position 1 in main's open view should land between a and b
        // regardless of the other-list and done items in between.
        let mid = doc.add_item_at(&l, "mid", 1).unwrap();
        assert_eq!(doc.open_item_ids(&l), vec![a, mid, b]);
    }

    #[test]
    fn add_item_at_emits_item_added_with_open_index() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let _a = doc.add_item(&l, "a").unwrap();
        let _b = doc.add_item(&l, "b").unwrap();
        let _ = doc.drain_events();
        let mid = doc.add_item_at(&l, "mid", 1).unwrap();
        let evs = doc.drain_events();
        assert_eq!(evs.len(), 1);
        match &evs[0] {
            AppEvent::ItemAdded { id, open_index, .. } => {
                assert_eq!(id, &mid);
                assert_eq!(*open_index, Some(1));
            }
            other => panic!("expected ItemAdded, got {other:?}"),
        }
    }

    #[test]
    fn local_move_item_emits_destination_open_index() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let first = doc.add_item(&l, "first").unwrap();
        let moved = doc.add_item(&l, "moved").unwrap();
        let third = doc.add_item(&l, "third").unwrap();
        let _ = doc.drain_events();

        doc.move_item(&moved, &l, 0).unwrap();

        assert_eq!(doc.open_item_ids(&l), vec![moved.clone(), first, third]);
        let evs = doc.drain_events();
        assert!(
            evs.iter().any(
                |e| matches!(e, AppEvent::ItemMoved { id, open_index } if id == &moved && *open_index == Some(0))
            ),
            "expected ItemMoved to open index 0, got {evs:?}"
        );
    }

    #[test]
    fn set_items_binned_small_batch_is_surgical_and_restores_position() {
        let doc = Doc::new().unwrap();
        let first = doc.add_item(LIST_INBOX, "first").unwrap();
        let second = doc.add_item(LIST_INBOX, "second").unwrap();
        let third = doc.add_item(LIST_INBOX, "third").unwrap();
        let _ = doc.drain_events();

        // Below the bulk threshold: exactly one per-item event, no
        // whole-doc diff artifacts (which would add ItemMoved noise).
        doc.set_items_binned(&[second.as_str()], true).unwrap();
        let evs = doc.drain_events();
        match evs.as_slice() {
            [
                AppEvent::ItemLifecycleChanged {
                    id,
                    binned_at,
                    open_index,
                    ..
                },
            ] => {
                assert_eq!(id, &second);
                assert!(binned_at.is_some());
                assert_eq!(*open_index, None);
            }
            other => panic!("expected one surgical ItemLifecycleChanged, got {other:?}"),
        }
        assert_open_projection_matches_doc(&doc);
        assert_eq!(
            doc.open_item_ids(LIST_INBOX),
            vec![first.clone(), third.clone()]
        );

        // Restore: re-enters the open projection at its former position
        // (between first and third — the entry never moved), and the
        // event says so.
        doc.set_items_binned(&[second.as_str()], false).unwrap();
        let evs = doc.drain_events();
        match evs.as_slice() {
            [
                AppEvent::ItemLifecycleChanged {
                    id,
                    binned_at,
                    open_index,
                    ..
                },
            ] => {
                assert_eq!(id, &second);
                assert!(binned_at.is_none());
                assert_eq!(*open_index, Some(1));
            }
            other => panic!("expected one surgical ItemLifecycleChanged, got {other:?}"),
        }
        assert_open_projection_matches_doc(&doc);
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![first, second, third]);
    }

    #[test]
    fn set_items_binned_updates_many_in_one_call() {
        let doc = Doc::new().unwrap();
        let first = doc.add_item(LIST_INBOX, "first").unwrap();
        let second = doc.add_item(LIST_INBOX, "second").unwrap();

        doc.set_items_binned(&[first.as_str(), second.as_str()], true)
            .unwrap();

        assert_eq!(doc.open_item_ids(LIST_INBOX), Vec::<String>::new());
        assert_eq!(doc.binned_item_ids().len(), 2);
    }

    #[test]
    fn delete_binned_items_removes_many_in_one_call() {
        let doc = Doc::new().unwrap();
        let keep = doc.add_item(LIST_INBOX, "keep").unwrap();
        let first = doc.add_item(LIST_INBOX, "first").unwrap();
        let second = doc.add_item(LIST_INBOX, "second").unwrap();
        doc.set_items_binned(&[first.as_str(), second.as_str()], true)
            .unwrap();

        doc.delete_binned_items(&[first.as_str(), second.as_str()])
            .unwrap();

        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![keep]);
        assert_eq!(doc.binned_item_ids(), Vec::<String>::new());
    }

    #[test]
    #[test]
    fn add_items_at_inserts_in_order() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let a = doc.add_item(&l, "a").unwrap();
        let b = doc.add_item(&l, "b").unwrap();
        let ids = doc.add_items_at(&l, &["x", "y", "z"], 1).unwrap();
        assert_eq!(ids.len(), 3);
        assert_eq!(
            doc.open_item_ids(&l),
            vec![a, ids[0].clone(), ids[1].clone(), ids[2].clone(), b],
        );
    }

    #[test]
    fn add_items_at_appends_when_target_past_end() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let ids = doc.add_items_at(LIST_INBOX, &["x", "y"], 99).unwrap();
        assert_eq!(
            doc.open_item_ids(LIST_INBOX),
            vec![a, ids[0].clone(), ids[1].clone()]
        );
    }

    #[test]
    fn add_items_at_emits_one_event_per_item_with_increasing_open_indices() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let _a = doc.add_item(&l, "a").unwrap();
        let _b = doc.add_item(&l, "b").unwrap();
        let _ = doc.drain_events();
        let ids = doc.add_items_at(&l, &["x", "y"], 1).unwrap();
        let evs = doc.drain_events();
        let added: Vec<(String, Option<usize>)> = evs
            .iter()
            .filter_map(|e| match e {
                AppEvent::ItemAdded { id, open_index, .. } => Some((id.clone(), *open_index)),
                _ => None,
            })
            .collect();
        assert_eq!(added.len(), 2);
        assert_eq!(added[0], (ids[0].clone(), Some(1)));
        assert_eq!(added[1], (ids[1].clone(), Some(2)));
    }

    #[test]
    fn add_items_at_takes_an_untitled_item_in_a_batch() {
        let doc = Doc::new().unwrap();
        let ids = doc
            .add_items_at(LIST_INBOX, &["ok", "  ", "also ok"], 0)
            .unwrap();
        let texts: Vec<String> = ids
            .iter()
            .map(|id| doc.get_item(id).unwrap().text)
            .collect();
        assert_eq!(texts, vec!["ok", "", "also ok"]);
    }

    #[test]
    fn add_items_at_empty_input_is_a_noop() {
        let doc = Doc::new().unwrap();
        let _ = doc.drain_events();
        let ids = doc.add_items_at(LIST_INBOX, &[], 0).unwrap();
        assert!(ids.is_empty());
        assert!(doc.drain_events().is_empty());
    }

    #[test]
    fn snapshot_events_materializes_current_state() {
        let doc = Doc::new().unwrap();
        let other = doc.add_list("Other").unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(&other, "b").unwrap();
        doc.set_doc_name(Some("Household")).unwrap();
        let _ = doc.drain_events();

        let snap = doc.snapshot_events();
        assert!(snap.iter().any(|e| matches!(
            e,
            AppEvent::SettingsChanged { doc_name: Some(name), .. } if name == "Household"
        )));
        // ListAdded events come first, then ItemAdded events.
        let lists: Vec<&str> = snap
            .iter()
            .filter_map(|e| match e {
                AppEvent::ListAdded { id, .. } => Some(id.as_str()),
                _ => None,
            })
            .collect();
        let items: Vec<&str> = snap
            .iter()
            .filter_map(|e| match e {
                AppEvent::ItemAdded { id, .. } => Some(id.as_str()),
                _ => None,
            })
            .collect();
        // Main is virtual; no ListAdded is emitted for it.
        assert!(!lists.contains(&LIST_INBOX));
        assert!(lists.contains(&other.as_str()));
        assert!(items.contains(&a.as_str()));
        assert!(items.contains(&b.as_str()));
    }

    #[test]
    fn export_json_string_is_valid_pretty_json() {
        let doc = Doc::new().unwrap();
        let other = doc.add_list("Other").unwrap();
        let _ = doc.add_item(LIST_INBOX, "a").unwrap();
        let _ = doc.add_item(&other, "b").unwrap();

        let s = doc.export_json_string();
        // Pretty form has at least one newline; validates that the
        // method went through `to_string_pretty`, not a compact dump.
        assert!(s.contains('\n'));
        // Round-trips through serde_json into the same struct.
        let parsed: JsonExport = serde_json::from_str(&s).unwrap();
        assert_eq!(parsed, doc.export_json());
    }

    #[test]
    fn import_json_preserves_list_ids_and_routes_inbox_locally() {
        let src = Doc::new().unwrap();
        let other = src.add_list("Other").unwrap();
        let _ = src.add_item(LIST_INBOX, "in-main").unwrap();
        let _ = src.add_item(&other, "in-other").unwrap();
        let export = src.export_json();

        let dst = Doc::new().unwrap();
        let summary = dst.import_json(&export).unwrap();

        assert_eq!(summary.lists_added, 1);
        assert_eq!(summary.items_added, 2);
        assert_eq!(summary.items_skipped, 0);

        let dst_lists = dst.all_lists();
        assert_eq!(dst_lists.len(), 1);
        assert_eq!(dst_lists[0].name, "Other");
        // The source's list id is preserved: that is what lets a later
        // re-import of the same file find this list and skip it.
        assert_eq!(dst_lists[0].id, other);

        let texts_main: Vec<String> = dst
            .iter_items()
            .filter(|i| i.list_id == LIST_INBOX)
            .map(|i| i.text)
            .collect();
        assert_eq!(texts_main, vec!["in-main"]);

        let texts_other: Vec<String> = dst
            .iter_items()
            .filter(|i| i.list_id == dst_lists[0].id)
            .map(|i| i.text)
            .collect();
        assert_eq!(texts_other, vec!["in-other"]);
    }

    #[test]
    fn import_json_round_trips_list_icon() {
        let src = Doc::new().unwrap();
        let with_icon = src.add_list("Errands").unwrap();
        src.set_list_icon(&with_icon, "🛒").unwrap();
        let _plain = src.add_list("Notes").unwrap();
        let export = src.export_json();

        // The icon rides on the source list's export entry (and Inbox has
        // none), while an iconless list serializes with the key absent.
        let exported = export
            .lists
            .iter()
            .find(|l| l.id == with_icon)
            .expect("source list in export");
        assert_eq!(exported.icon.as_deref(), Some("🛒"));

        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();

        let icons: Vec<(String, Option<String>)> = dst
            .all_lists()
            .into_iter()
            .map(|l| (l.name, l.icon))
            .collect();
        assert!(icons.contains(&("Errands".to_string(), Some("🛒".to_string()))));
        assert!(icons.contains(&("Notes".to_string(), None)));
    }

    #[test]
    fn export_json_omits_focus_when_empty_and_carries_it_in_order() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();

        // No focus refs → the key is absent (pre-focus dump byte-compat).
        assert!(!doc.export_json_string().contains("\"focus\""));

        doc.add_to_focus(&b, usize::MAX).unwrap();
        doc.add_to_focus(&a, usize::MAX).unwrap();
        let export = doc.export_json();
        assert_eq!(export.focus, vec![b.clone(), a.clone()]);
    }

    #[test]
    fn import_json_round_trips_focus_order_onto_preserved_ids() {
        let src = Doc::new().unwrap();
        let a = src.add_item(LIST_INBOX, "alpha").unwrap();
        let b = src.add_item(LIST_INBOX, "beta").unwrap();
        let _ = src.add_item(LIST_INBOX, "gamma").unwrap();
        src.add_to_focus(&b, usize::MAX).unwrap();
        src.add_to_focus(&a, usize::MAX).unwrap();
        let export = src.export_json();

        // The destination already curates its own Focus — imported refs
        // append after it rather than disturbing local order.
        let dst = Doc::new().unwrap();
        let local = dst.add_item(LIST_INBOX, "local").unwrap();
        dst.add_to_focus(&local, usize::MAX).unwrap();

        let summary = dst.import_json(&export).unwrap();
        assert_eq!(summary.focus_added, 2);

        let focus_texts: Vec<String> = dst.focus_view().into_iter().map(|i| i.text).collect();
        assert_eq!(focus_texts, vec!["local", "beta", "alpha"]);
        // Ids are preserved, so the refs name the source ids verbatim.
        let focus_ids: Vec<String> = dst.focus_view().into_iter().map(|i| i.id).collect();
        assert_eq!(focus_ids[1..], [b, a]);
    }

    #[test]
    fn import_json_drops_the_assignee_only_into_the_personal_workspace() {
        let src = Doc::new().unwrap();
        let id = src.add_item(LIST_INBOX, "theirs").unwrap();
        src.set_item_assignee(&id, Some("acct-1")).unwrap();
        let export = src.export_json();

        let shared = Doc::new().unwrap();
        shared.import_json(&export).unwrap();
        assert_eq!(
            shared.get_item(&id).unwrap().assignee.as_deref(),
            Some("acct-1")
        );

        let mut home = Doc::new().unwrap();
        home.set_personal(true);
        let summary = home.import_json(&export).unwrap();
        assert_eq!(summary.items_added, 1);
        assert_eq!(home.get_item(&id).unwrap().assignee, None);
    }

    #[test]
    fn import_json_twice_is_a_no_op() {
        let src = Doc::new().unwrap();
        let work = src.add_list("Work").unwrap();
        let a = src.add_item(LIST_INBOX, "alpha").unwrap();
        let b = src.add_item(&work, "beta").unwrap();
        let _c = src.add_item(&work, "gamma").unwrap();
        src.set_item_lifecycle(&b, ItemLifecycle::Done).unwrap();
        src.add_to_focus(&a, usize::MAX).unwrap();
        let export = src.export_json();

        let dst = Doc::new().unwrap();
        let first = dst.import_json(&export).unwrap();
        assert_eq!(
            (first.lists_added, first.items_added, first.focus_added),
            (1, 3, 1)
        );
        assert_eq!((first.lists_existing, first.items_existing), (0, 0));
        let lists_after_first = dst.all_lists();
        let items_after_first: Vec<ItemView> = dst.iter_items().collect();
        let focus_after_first = dst.focus_refs();

        let second = dst.import_json(&export).unwrap();
        assert_eq!(
            (second.lists_added, second.items_added, second.focus_added),
            (0, 0, 0)
        );
        assert_eq!((second.lists_existing, second.items_existing), (1, 3));
        assert_eq!(second.items_skipped, 0);
        assert_eq!(dst.all_lists(), lists_after_first);
        assert_eq!(dst.iter_items().collect::<Vec<_>>(), items_after_first);
        assert_eq!(dst.focus_refs(), focus_after_first);
    }

    #[test]
    fn import_json_leaves_matched_rows_untouched() {
        let src = Doc::new().unwrap();
        let work = src.add_list("Work").unwrap();
        let a = src.add_item(&work, "original").unwrap();
        src.add_to_focus(&a, usize::MAX).unwrap();
        let export = src.export_json();

        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();
        // Local edits after the first import: rename the list, archive
        // it, and move / rewrite / un-focus the item.
        dst.rename_list(&work, "Renamed").unwrap();
        dst.set_list_archived(&work, true).unwrap();
        dst.edit_item_text(&a, "edited locally").unwrap();
        dst.move_item(&a, LIST_INBOX, usize::MAX).unwrap();
        dst.set_item_lifecycle(&a, ItemLifecycle::InProgress)
            .unwrap();
        dst.remove_from_focus(&a).unwrap();

        let summary = dst.import_json(&export).unwrap();
        assert_eq!((summary.lists_existing, summary.items_existing), (1, 1));
        assert_eq!(
            (
                summary.lists_added,
                summary.items_added,
                summary.focus_added
            ),
            (0, 0, 0)
        );
        let list = dst.get_list_meta(&work).unwrap();
        assert_eq!(list.name, "Renamed");
        assert!(list.archived_at.is_some());
        let item = dst.get_item(&a).unwrap();
        assert_eq!(item.text, "edited locally");
        assert_eq!(item.list_id, LIST_INBOX);
        assert_eq!(item.state, WorkflowState::InProgress);
        assert!(dst.focus_refs().is_empty());
        // The whole file matched, so nothing new entered the doc (the one
        // list is the archived original — `all_lists` includes archived).
        assert_eq!(dst.iter_items().count(), 1);
        assert_eq!(dst.all_lists().len(), 1);
    }

    #[test]
    fn import_json_mints_ids_for_blank_or_malformed_ids() {
        // A hand-written file: the list id is a human label, the item has
        // no id at all, and the item references the list by that label.
        let mut export = Doc::new().unwrap().export_json();
        export.lists.push(ExportList {
            id: "groceries".to_string(),
            name: "Groceries".to_string(),
            icon: None,
            view: None,
            archived_at: None,
            created_at: None,
            builtin: false,
            parent: None,
        });
        export.items.push(ExportItem {
            id: String::new(),
            text: "milk".to_string(),
            notes: String::new(),
            list_id: "groceries".to_string(),
            lifecycle: ExportLifecycle {
                state: "backlog".to_string(),
                at: 1,
                from_state: None,
            },
            when: None,
            when_suggested: None,
            event: false,
            duration: None,
            place: None,
            created_at: 1,
            created_by: None,
            assignee: None,
            subtasks: Vec::new(),
            files: Vec::new(),
            started_at: None,
            done_at: None,
            binned_at: None,
            inbox_at: None,
        });

        let dst = Doc::new().unwrap();
        let summary = dst.import_json(&export).unwrap();
        assert_eq!((summary.lists_added, summary.items_added), (1, 1));
        let list = &dst.all_lists()[0];
        assert_eq!(list.name, "Groceries");
        assert!(is_well_formed_id(&list.id), "label replaced by a minted id");
        let item = dst.iter_items().next().unwrap();
        assert!(is_well_formed_id(&item.id));
        // The in-file reference still resolved: the item landed in the
        // freshly minted list, not in `inbox`.
        assert_eq!(item.list_id, list.id);

        // Minted ids can never match, so such a file is *not* idempotent:
        // a second import adds the rows again.
        let again = dst.import_json(&export).unwrap();
        assert_eq!((again.lists_added, again.items_added), (1, 1));
        assert_eq!((again.lists_existing, again.items_existing), (0, 0));
    }

    #[test]
    fn import_json_str_accepts_rows_without_id_keys() {
        let json = r#"{
            "version": 1,
            "settings": { "showListCounts": false },
            "lists": [
                { "name": "Work", "createdAt": 1, "builtin": false }
            ],
            "items": [
                { "text": "no ids at all", "notes": "", "lifecycle": { "state": "backlog", "at": 1 }, "createdAt": 1 }
            ]
        }"#;
        let doc = Doc::new().unwrap();
        let summary = doc.import_json_str(json).unwrap();
        assert_eq!((summary.lists_added, summary.items_added), (1, 1));
        // No `listId` → `inbox`, the same orphan rule as an unknown list.
        let item = doc.iter_items().next().unwrap();
        assert_eq!(item.text, "no ids at all");
        assert_eq!(item.list_id, LIST_INBOX);
        assert!(is_well_formed_id(&item.id));
    }

    #[test]
    fn import_json_does_not_duplicate_focus_refs_the_doc_already_holds() {
        // Preserved ids mean an imported ref can name an item already in
        // local Focus: a file that carries item `a` in Focus, imported
        // into a doc where `a` was added by a sibling file and focused
        // locally since. The dedup set is seeded with local refs.
        let src = Doc::new().unwrap();
        let a = src.add_item(LIST_INBOX, "alpha").unwrap();
        let export_items_only = src.export_json();
        src.add_to_focus(&a, usize::MAX).unwrap();
        let export_with_focus = src.export_json();

        let dst = Doc::new().unwrap();
        dst.import_json(&export_items_only).unwrap();
        dst.add_to_focus(&a, usize::MAX).unwrap();
        let summary = dst.import_json(&export_with_focus).unwrap();
        assert_eq!(summary.focus_added, 0);
        assert_eq!(dst.focus_refs().len(), 1);
        // Same again with the item *not* locally focused: the ref is to
        // a skipped (already present) item, so it still isn't re-added —
        // the doc's own Focus curation wins.
        dst.remove_from_focus(&a).unwrap();
        let summary = dst.import_json(&export_with_focus).unwrap();
        assert_eq!(summary.focus_added, 0);
        assert!(dst.focus_refs().is_empty());
    }

    #[test]
    fn import_json_drops_unresolvable_focus_refs() {
        let src = Doc::new().unwrap();
        let a = src.add_item(LIST_INBOX, "kept").unwrap();
        let mut export = src.export_json();
        // Hand-edited garbage: unknown id, foreign-doc ref, and a
        // duplicate of a valid ref.
        export.focus = vec![
            a.clone(),
            "missing".to_string(),
            format!("deadbeef:{a}"),
            a.clone(),
        ];

        let dst = Doc::new().unwrap();
        let summary = dst.import_json(&export).unwrap();
        assert_eq!(summary.focus_added, 1);
        let focus_texts: Vec<String> = dst.focus_view().into_iter().map(|i| i.text).collect();
        assert_eq!(focus_texts, vec!["kept"]);
    }

    #[test]
    fn import_json_drops_focus_refs_to_non_open_items() {
        let src = Doc::new().unwrap();
        let open = src.add_item(LIST_INBOX, "open").unwrap();
        let done = src.add_item(LIST_INBOX, "done-later").unwrap();
        src.add_to_focus(&done, usize::MAX).unwrap();
        src.add_to_focus(&open, usize::MAX).unwrap();
        let mut export = src.export_json();
        // Simulate a hand-edited dump where a focus ref points at a Done
        // item (a live doc self-compacts these, so force it in the JSON).
        for item in &mut export.items {
            if item.text == "done-later" {
                item.lifecycle = ExportLifecycle {
                    state: "done".to_string(),
                    at: 42,
                    from_state: None,
                };
            }
        }

        let dst = Doc::new().unwrap();
        let summary = dst.import_json(&export).unwrap();
        assert_eq!(summary.focus_added, 1);
        let focus_texts: Vec<String> = dst.focus_view().into_iter().map(|i| i.text).collect();
        assert_eq!(focus_texts, vec!["open"]);
    }

    #[test]
    fn import_json_preserves_timestamps_done_binned_and_notes() {
        let src = Doc::new().unwrap();
        let a = src.add_item(LIST_INBOX, "alpha").unwrap();
        let b = src.add_item(LIST_INBOX, "beta").unwrap();
        let c = src.add_item(LIST_INBOX, "gamma").unwrap();
        set_notes(&src, &a, "alpha notes");
        src.set_item_done(&b, true).unwrap();
        src.set_item_binned(&c, true).unwrap();

        let src_view_a = src.get_item(&a).unwrap();
        let src_view_b = src.get_item(&b).unwrap();
        let src_view_c = src.get_item(&c).unwrap();
        let export = src.export_json();

        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();

        let imported: Vec<ItemView> = dst.iter_items().collect();
        let by_text = |t: &str| imported.iter().find(|i| i.text == t).unwrap();
        let ia = by_text("alpha");
        let ib = by_text("beta");
        let ic = by_text("gamma");

        assert_eq!(ia.notes, "alpha notes");
        assert_eq!(ia.created_at, src_view_a.created_at);

        assert_eq!(ib.done_at, src_view_b.done_at);
        assert!(ib.done_at.is_some());

        assert_eq!(ic.binned_at, src_view_c.binned_at);
        assert!(ic.binned_at.is_some());
    }

    #[test]
    fn date_only_when_rejects_impossible_calendar_dates() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "task").unwrap();
        let _ = doc.drain_events();

        for bad in [
            "2026-7-15",     // single-digit month
            "2026-13-01",    // month out of range
            "2026-02-30",    // day out of range for February
            "2026-00-10",    // zero month
            "2026-01-00",    // zero day
            "07/15/2026",    // wrong separators
            "1752566400000", // unix millis
            "not-a-date",
            "",
        ] {
            let err = doc.set_item_when(&id, Some(bad)).unwrap_err();
            assert!(
                matches!(err, DocError::Invalid(_)),
                "expected Invalid for {bad:?}, got {err:?}"
            );
        }
        // Nothing was written and no event fired.
        assert_eq!(doc.get_item(&id).unwrap().when, None);
        assert!(doc.drain_events().is_empty());

        // A leap day in a leap year is accepted.
        doc.set_item_when(&id, Some("2028-02-29")).unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().when.as_deref(),
            Some("2028-02-29")
        );
        // The same day in a non-leap year is rejected.
        assert!(doc.set_item_when(&id, Some("2027-02-29")).is_err());
    }

    #[test]
    fn set_and_clear_item_assignee() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "call the plumber").unwrap();
        let _ = doc.drain_events();
        assert_eq!(doc.get_item(&id).unwrap().assignee, None);

        doc.set_item_assignee(&id, Some("  acct-1  ")).unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().assignee.as_deref(),
            Some("acct-1")
        );
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemAssigneeChanged {
                id: id.clone(),
                assignee: Some("acct-1".into()),
            }]
        );

        // The value already held: nothing written, nothing announced.
        doc.set_item_assignee(&id, Some("acct-1")).unwrap();
        assert!(doc.drain_events().is_empty());

        // Reassigning replaces: there is one assignee.
        doc.set_item_assignee(&id, Some("acct-2")).unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().assignee.as_deref(),
            Some("acct-2")
        );
        let _ = doc.drain_events();

        doc.set_item_assignee(&id, None).unwrap();
        assert_eq!(doc.get_item(&id).unwrap().assignee, None);
        assert!(doc.find_item(&id).unwrap().get(KEY_ASSIGNEE).is_none());
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemAssigneeChanged {
                id: id.clone(),
                assignee: None,
            }]
        );
        doc.set_item_assignee(&id, None).unwrap();
        assert!(doc.drain_events().is_empty());
    }

    #[test]
    fn set_item_assignee_rejects_empty_overlong_and_unknown_item() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "x").unwrap();
        for bad in ["", "   ", &"a".repeat(MAX_ASSIGNEE_LEN + 1)] {
            assert!(matches!(
                doc.set_item_assignee(&id, Some(bad)).unwrap_err(),
                DocError::Invalid(_)
            ));
        }
        assert_eq!(doc.get_item(&id).unwrap().assignee, None);
        assert!(matches!(
            doc.set_item_assignee(&"0".repeat(32), Some("acct-1"))
                .unwrap_err(),
            DocError::ItemNotFound(_)
        ));
    }

    #[test]
    fn assignee_survives_export_import_and_duplicate() {
        let src = Doc::new().unwrap();
        let id = src.add_item(LIST_INBOX, "mine").unwrap();
        src.set_item_assignee(&id, Some("acct-1")).unwrap();
        let copy = src.duplicate_item(&id).unwrap();
        assert_eq!(
            src.get_item(&copy).unwrap().assignee.as_deref(),
            Some("acct-1")
        );

        let export = src.export_json();
        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();
        assert!(
            dst.iter_items()
                .all(|i| i.assignee.as_deref() == Some("acct-1"))
        );
    }

    #[test]
    fn assignee_converges_between_peers() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "sync me").unwrap();
        let seed = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let mut b = Doc::empty();
        b.apply_remote(&dek, &seed).unwrap();
        let _ = a.drain_events();
        let _ = b.drain_events();

        a.set_item_assignee(&id, Some("acct-b")).unwrap();
        let frame = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.apply_remote(&dek, &frame).unwrap();
        assert_eq!(b.get_item(&id).unwrap().assignee.as_deref(), Some("acct-b"));
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert!(b.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ItemAssigneeChanged { id: eid, assignee: Some(who) }
                if eid == &id && who == "acct-b"
        )));

        a.set_item_assignee(&id, None).unwrap();
        let frame = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &frame).unwrap();
        assert_eq!(b.get_item(&id).unwrap().assignee, None);
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert!(b.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ItemAssigneeChanged { id: eid, assignee: None } if eid == &id
        )));
    }

    #[test]
    fn subtasks_add_tick_rename_move_remove() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "shopping").unwrap();
        let _ = doc.drain_events();
        assert!(doc.get_item(&id).unwrap().subtasks.is_empty());

        let milk = doc.add_subtask(&id, "  milk ", None, false).unwrap();
        let eggs = doc.add_subtask(&id, "eggs", None, false).unwrap();
        let bread = doc.add_subtask(&id, "bread", Some(0), false).unwrap();
        let texts = |doc: &Doc| -> Vec<String> {
            doc.get_item(&id)
                .unwrap()
                .subtasks
                .into_iter()
                .map(|s| format!("{}{}", if s.done { "x " } else { "" }, s.text))
                .collect()
        };
        assert_eq!(texts(&doc), ["bread", "milk", "eggs"]);
        let events = doc.drain_events();
        assert_eq!(events.len(), 3);
        assert!(matches!(
            &events[2],
            AppEvent::ItemSubtasksChanged { id: eid, subtasks } if eid == &id && subtasks.len() == 3
        ));

        doc.set_subtask_done(&id, &milk, true).unwrap();
        doc.set_subtask_text(&id, &eggs, "a dozen eggs").unwrap();
        assert_eq!(texts(&doc), ["bread", "x milk", "a dozen eggs"]);
        assert_eq!(doc.drain_events().len(), 2);
        // Writes of the current value are no-ops: no commit, no event.
        doc.set_subtask_done(&id, &milk, true).unwrap();
        doc.set_subtask_text(&id, &eggs, "a dozen eggs").unwrap();
        doc.move_subtask(&id, &bread, 0).unwrap();
        assert!(doc.drain_events().is_empty());

        doc.move_subtask(&id, &bread, 99).unwrap();
        assert_eq!(texts(&doc), ["x milk", "a dozen eggs", "bread"]);
        doc.move_subtask(&id, &bread, 1).unwrap();
        assert_eq!(texts(&doc), ["x milk", "bread", "a dozen eggs"]);
        doc.remove_subtask(&id, &milk).unwrap();
        assert_eq!(texts(&doc), ["bread", "a dozen eggs"]);

        // A tick is one workspace undo step.
        doc.set_subtask_done(&id, &bread, true).unwrap();
        assert!(doc.undo().unwrap());
        assert_eq!(texts(&doc), ["bread", "a dozen eggs"]);

        // A subtask added ticked is one step too.
        doc.add_subtask(&id, "flour", None, true).unwrap();
        assert_eq!(texts(&doc), ["bread", "a dozen eggs", "x flour"]);
        assert!(doc.undo().unwrap());
        assert_eq!(texts(&doc), ["bread", "a dozen eggs"]);

        let _ = doc.drain_events();
        for bad in ["", "   ", &"a".repeat(MAX_SUBTASK_TEXT_CHARS + 1)] {
            assert!(matches!(
                doc.add_subtask(&id, bad, None, false).unwrap_err(),
                DocError::Invalid(_)
            ));
            assert!(matches!(
                doc.set_subtask_text(&id, &bread, bad).unwrap_err(),
                DocError::Invalid(_)
            ));
        }
        assert!(doc.set_subtask_done(&id, &milk, true).is_err());
        assert!(doc.remove_subtask(&id, "nope").is_err());
        assert!(doc.add_subtask(&"0".repeat(32), "x", None, false).is_err());
        assert!(doc.drain_events().is_empty());
        assert_eq!(texts(&doc), ["bread", "a dozen eggs"]);
    }

    #[test]
    fn subtasks_survive_export_import_duplicate_and_cross_doc_move() {
        let src = Doc::new().unwrap();
        let id = src.add_item(LIST_INBOX, "trip").unwrap();
        src.add_subtask(&id, "passport", None, false).unwrap();
        let charger = src.add_subtask(&id, "charger", None, false).unwrap();
        src.set_subtask_done(&id, &charger, true).unwrap();
        let shape = |doc: &Doc, id: &str| -> Vec<(String, bool)> {
            doc.get_item(id)
                .unwrap()
                .subtasks
                .into_iter()
                .map(|s| (s.text, s.done))
                .collect()
        };
        let want = vec![
            ("passport".to_string(), false),
            ("charger".to_string(), true),
        ];

        let copy = src.duplicate_item(&id).unwrap();
        assert_eq!(shape(&src, &copy), want);

        let dst = Doc::new().unwrap();
        dst.import_json(&src.export_json()).unwrap();
        assert_eq!(shape(&dst, &id), want);
        assert_eq!(
            dst.get_item(&id).unwrap().subtasks,
            src.get_item(&id).unwrap().subtasks
        );

        let other = Doc::new().unwrap();
        move_items_across_docs(&src, &other, &[&id], LIST_INBOX, 0, None).unwrap();
        assert!(src.get_item(&id).is_none());
        assert_eq!(shape(&other, &id), want);
    }

    #[test]
    fn subtasks_converge_between_peers() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "sync me").unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);
        let texts = |doc: &Doc| -> Vec<String> {
            doc.get_item(&id)
                .unwrap()
                .subtasks
                .into_iter()
                .map(|s| format!("{}{}", if s.done { "x " } else { "" }, s.text))
                .collect()
        };

        // Both peers add the item's first subtask offline: one list.
        a.add_subtask(&id, "from a", None, false).unwrap();
        b.add_subtask(&id, "from b", None, false).unwrap();
        let fa = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let fb = b.pending_export(&dek).unwrap().unwrap();
        b.mark_persisted();
        let _ = (a.drain_events(), b.drain_events());
        a.apply_remote(&dek, &fb).unwrap();
        b.apply_remote(&dek, &fa).unwrap();
        assert_eq!(texts(&a).len(), 2);
        assert_eq!(texts(&a), texts(&b));
        assert_eq!(a.fingerprint(), b.fingerprint());
        // The remote add is one surgical event, not a resync.
        let events = b.drain_events();
        assert_eq!(events.len(), 1, "{events:?}");
        assert!(matches!(
            &events[0],
            AppEvent::ItemSubtasksChanged { id: eid, subtasks } if eid == &id && subtasks.len() == 2
        ));
        let _ = a.drain_events();

        // Ticks on different subtasks, made concurrently, both land.
        let subs = a.get_item(&id).unwrap().subtasks;
        a.set_subtask_done(&id, &subs[0].id, true).unwrap();
        b.set_subtask_done(&id, &subs[1].id, true).unwrap();
        let fa = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let fb = b.pending_export(&dek).unwrap().unwrap();
        b.mark_persisted();
        a.apply_remote(&dek, &fb).unwrap();
        b.apply_remote(&dek, &fa).unwrap();
        assert!(texts(&a).iter().all(|t| t.starts_with("x ")));
        assert_eq!(texts(&a), texts(&b));
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert!(
            !b.drain_events()
                .iter()
                .any(|e| matches!(e, AppEvent::FullResync))
        );

        // A remote item arriving with subtasks carries them on the add.
        let fresh = a.add_item(LIST_INBOX, "new").unwrap();
        a.add_subtask(&fresh, "inside", None, false).unwrap();
        let fa = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &fa).unwrap();
        assert!(b.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ItemAdded { id: eid, subtasks, .. } if eid == &fresh && subtasks.len() == 1
        )));
    }

    fn file_id(n: u8) -> String {
        format!("{n:032x}")
    }

    fn file_names(doc: &Doc, item_id: &str) -> Vec<String> {
        doc.get_item(item_id)
            .unwrap()
            .files
            .into_iter()
            .map(|f| f.name)
            .collect()
    }

    #[test]
    fn files_attach_rename_remove_and_undo() {
        let mut doc = Doc::new().unwrap();
        doc.set_author(Some("acct-1"));
        let id = doc.add_item(LIST_INBOX, "trip").unwrap();
        let _ = doc.drain_events();
        assert!(doc.get_item(&id).unwrap().files.is_empty());

        let (ticket, map) = (file_id(2), file_id(1));
        doc.attach_file(
            &id,
            &ticket,
            "  ticket.pdf ",
            "application/pdf",
            1234,
            &[7; 32],
        )
        .unwrap();
        doc.attach_file(&id, &map, "map.png", "", 0, &[9; 32])
            .unwrap();
        let files = doc.get_item(&id).unwrap().files;
        assert_eq!(files.len(), 2);
        let pdf = files.iter().find(|f| f.id == ticket).unwrap();
        assert_eq!(
            (pdf.name.as_str(), pdf.mime.as_str(), pdf.size),
            ("ticket.pdf", "application/pdf", 1234)
        );
        assert_eq!(pdf.created_by.as_deref(), Some("acct-1"));
        // `(created_at, id)` order, whatever order they were attached in.
        let mut sorted = files.clone();
        sorted.sort_by(|a, b| (a.created_at, &a.id).cmp(&(b.created_at, &b.id)));
        assert_eq!(files, sorted);
        assert_eq!(doc.file_key(&ticket), Some([7; 32]));
        assert_eq!(doc.file_owner(&map).as_deref(), Some(id.as_str()));
        let events = doc.drain_events();
        assert_eq!(events.len(), 2, "{events:?}");
        assert!(matches!(
            &events[1],
            AppEvent::ItemFilesChanged { id: eid, files } if eid == &id && files.len() == 2
        ));

        doc.rename_file(&ticket, "boarding pass.pdf").unwrap();
        assert_eq!(doc.drain_events().len(), 1);
        // The same name again writes nothing.
        doc.rename_file(&ticket, "boarding pass.pdf").unwrap();
        assert!(doc.drain_events().is_empty());
        assert!(file_names(&doc, &id).contains(&"boarding pass.pdf".to_string()));
        // A rename replaces the entry whole and keeps the rest of it.
        assert_eq!(doc.file_key(&ticket), Some([7; 32]));

        doc.remove_file(&map).unwrap();
        assert_eq!(file_names(&doc, &id), vec!["boarding pass.pdf"]);
        assert_eq!(doc.file_key(&map), None);
        let _ = doc.drain_events();

        // A removal is not an undo step: undo reverses the rename before
        // it, as one surgical event, and the removed file stays gone.
        assert!(doc.undo().unwrap());
        assert_eq!(file_names(&doc, &id), vec!["ticket.pdf"]);
        assert_eq!(doc.file_key(&map), None);
        let events = doc.drain_events();
        assert_eq!(events.len(), 1, "{events:?}");
        assert!(matches!(
            &events[0],
            AppEvent::ItemFilesChanged { id: eid, files } if eid == &id && files.len() == 1
        ));

        // Rejected input.
        let fresh = file_id(3);
        let key = [1u8; 32];
        for (item, fid, name, mime, key) in [
            (id.as_str(), ticket.as_str(), "again.pdf", "", &key[..]),
            (id.as_str(), "nope", "a.pdf", "", &key[..]),
            (id.as_str(), fresh.as_str(), "   ", "", &key[..]),
            (id.as_str(), fresh.as_str(), "a\nb.pdf", "", &key[..]),
            (id.as_str(), fresh.as_str(), "a.pdf", "", &key[..31]),
            (
                "0".repeat(32).as_str(),
                fresh.as_str(),
                "a.pdf",
                "",
                &key[..],
            ),
        ] {
            assert!(
                doc.attach_file(item, fid, name, mime, 1, key).is_err(),
                "{fid} {name:?}"
            );
        }
        assert!(
            doc.attach_file(&id, &fresh, &"x".repeat(256), "", 1, &key)
                .is_err()
        );
        assert!(doc.rename_file(&fresh, "a.pdf").is_err());
        assert!(doc.rename_file(&ticket, "").is_err());
        assert!(doc.remove_file(&fresh).is_err());
        assert!(doc.drain_events().is_empty());
    }

    #[test]
    fn files_follow_the_item_through_bin_delete_export_and_move() {
        let src = Doc::new().unwrap();
        let id = src.add_item(LIST_INBOX, "trip").unwrap();
        let keep = src.add_item(LIST_INBOX, "other").unwrap();
        let (a, b, c) = (file_id(1), file_id(2), file_id(3));
        src.attach_file(&id, &a, "a.pdf", "application/pdf", 10, &[1; 32])
            .unwrap();
        src.attach_file(&id, &b, "b.txt", "text/plain", 20, &[2; 32])
            .unwrap();
        src.attach_file(&keep, &c, "c.txt", "text/plain", 30, &[3; 32])
            .unwrap();

        // A duplicate takes no attachments.
        let copy = src.duplicate_item(&id).unwrap();
        assert!(src.get_item(&copy).unwrap().files.is_empty());

        // The JSON export names the files without their keys, and an
        // import ignores them: the bytes are not in the dump.
        let export = src.export_json();
        let exported = export.items.iter().find(|i| i.id == id).unwrap();
        assert_eq!(exported.files.len(), 2);
        assert!(exported.files.iter().all(|f| f.key.is_none()));
        let json = src.export_json_string();
        assert!(
            json.contains("\"a.pdf\"") && !json.contains("\"key\""),
            "{json}"
        );
        let imported = Doc::new().unwrap();
        imported.import_json(&export).unwrap();
        assert!(imported.get_item(&id).unwrap().files.is_empty());
        assert_eq!(imported.file_key(&a), None);

        // A cross-doc move carries the entries, keys included.
        let dst = Doc::new().unwrap();
        let _ = (src.drain_events(), dst.drain_events());
        move_items_across_docs(&src, &dst, &[&id], LIST_INBOX, 0, None).unwrap();
        assert_eq!(
            file_names(&dst, &id),
            file_names_sorted(&["a.pdf", "b.txt"])
        );
        assert_eq!(dst.file_key(&a), Some([1; 32]));
        assert_eq!(dst.file_key(&b), Some([2; 32]));
        assert!(dst.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ItemAdded { id: eid, files, .. } if eid == &id && files.len() == 2
        )));
        // The source let go of the item's entries and of nothing else.
        assert_eq!(src.file_key(&a), None);
        assert_eq!(src.file_key(&b), None);
        assert_eq!(src.file_key(&c), Some([3; 32]));
        // Undoing the release puts the item and its entries back.
        assert!(src.undo().unwrap());
        assert_eq!(src.get_item(&id).unwrap().files.len(), 2);
        assert_eq!(src.file_key(&a), Some([1; 32]));

        // The Bin keeps attachments; a hard delete takes them along.
        src.set_item_binned(&id, true).unwrap();
        assert_eq!(src.get_item(&id).unwrap().files.len(), 2);
        src.delete_binned(&id).unwrap();
        assert_eq!(src.file_key(&a), None);
        assert_eq!(src.file_owner(&b), None);
        assert_eq!(file_names(&src, &keep), vec!["c.txt"]);
    }

    #[test]
    fn files_removed_wait_marked_for_purge() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "trip").unwrap();
        let gone = a.add_item(LIST_INBOX, "going").unwrap();
        let (one, two, three) = (file_id(1), file_id(2), file_id(3));
        a.attach_file(&id, &one, "one.pdf", "", 1, &[1; 32])
            .unwrap();
        a.attach_file(&id, &two, "two.pdf", "", 2, &[2; 32])
            .unwrap();
        a.attach_file(&gone, &three, "three.pdf", "", 3, &[3; 32])
            .unwrap();
        assert!(a.files_to_purge().is_empty());

        // A removal and a hard delete both leave the entry behind,
        // marked: out of every view, listed for purge.
        a.remove_file(&one).unwrap();
        a.set_item_binned(&gone, true).unwrap();
        assert_eq!(a.files_to_purge(), vec![one.clone()]);
        a.delete_binned(&gone).unwrap();
        assert_eq!(a.files_to_purge(), vec![one.clone(), three.clone()]);
        assert_eq!(file_names(&a, &id), vec!["two.pdf"]);
        assert!(a.remove_file(&one).is_err());
        assert!(a.rename_file(&one, "x.pdf").is_err());
        // The id is still the server's until the purge is done.
        assert!(
            a.attach_file(&id, &one, "again.pdf", "", 1, &[1; 32])
                .is_err()
        );

        // The marks sync: another device can do the purge.
        let mut b = sync_fresh_peer(&mut a, &dek);
        assert_eq!(b.files_to_purge(), vec![one.clone(), three.clone()]);
        assert_eq!(file_names(&b, &id), vec!["two.pdf"]);

        // Forgetting deletes marked entries only, with no event and no
        // undo step, and is idempotent across devices.
        let undo_steps = b.undo_count();
        assert_eq!(b.forget_files(&[&one, &two, &three, "nope"]).unwrap(), 2);
        assert!(b.files_to_purge().is_empty());
        assert_eq!(b.file_key(&two), Some([2; 32]));
        assert_eq!(b.undo_count(), undo_steps);
        assert!(b.drain_events().is_empty());
        assert_eq!(a.forget_files(&[&three]).unwrap(), 1);
        let fa = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let fb = b.pending_export(&dek).unwrap().unwrap();
        b.mark_persisted();
        a.apply_remote(&dek, &fb).unwrap();
        b.apply_remote(&dek, &fa).unwrap();
        assert!(a.files_to_purge().is_empty());
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert_eq!(b.forget_files(&[&one]).unwrap(), 0);
    }

    #[test]
    fn files_removal_is_permanent_and_never_an_undo_step() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "trip").unwrap();
        let (one, two) = (file_id(1), file_id(2));
        doc.attach_file(&id, &one, "one.pdf", "", 1, &[1; 32])
            .unwrap();
        doc.attach_file(&id, &two, "two.pdf", "", 2, &[2; 32])
            .unwrap();

        // The removal asks for the bytes to be destroyed.
        doc.remove_file(&one).unwrap();
        assert_eq!(doc.files_to_purge(), vec![one.clone()]);
        assert_eq!(doc.files_to_destroy(), vec![one.clone()]);

        // Undo steps over it to the edit before (attaching `two`).
        assert!(doc.undo().unwrap());
        assert_eq!(doc.file_key(&two), None);
        assert_eq!(doc.file_key(&one), None);
        assert_eq!(doc.files_to_destroy(), vec![one.clone()]);

        // Undoing the attach of the removed file never brings it back.
        assert!(doc.undo().unwrap());
        assert_eq!(doc.file_key(&one), None);
        assert!(doc.get_item(&id).unwrap().files.is_empty());
        while doc.redo().unwrap() {}
        assert_eq!(doc.file_key(&one), None);
    }

    #[test]
    fn files_release_and_sweep_marks_are_not_destroyed() {
        let doc = Doc::new().unwrap();
        let keep = doc.add_item(LIST_INBOX, "moving").unwrap();
        let gone = doc.add_item(LIST_INBOX, "binned").unwrap();
        let (one, two) = (file_id(1), file_id(2));
        doc.attach_file(&keep, &one, "one.pdf", "", 1, &[1; 32])
            .unwrap();
        doc.attach_file(&gone, &two, "two.pdf", "", 2, &[2; 32])
            .unwrap();

        // The giving half of a cross-doc move: tombstone only, and undo
        // brings the files back.
        doc.release_items(&[&keep]).unwrap();
        assert_eq!(doc.files_to_purge(), vec![one.clone()]);
        assert!(doc.files_to_destroy().is_empty());
        assert!(doc.undo().unwrap());
        assert_eq!(doc.file_key(&one), Some([1; 32]));

        // A hard delete is permanent.
        doc.set_item_binned(&gone, true).unwrap();
        doc.delete_binned(&gone).unwrap();
        assert_eq!(doc.files_to_destroy(), vec![two.clone()]);
    }

    fn file_names_sorted(names: &[&str]) -> Vec<String> {
        names.iter().map(|n| n.to_string()).collect()
    }

    #[test]
    fn files_sweep_marks_entries_whose_item_is_gone() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let keep = a.add_item(LIST_INBOX, "keep").unwrap();
        let gone = a.add_item(LIST_INBOX, "gone").unwrap();
        let (kept, late) = (file_id(1), file_id(2));
        a.attach_file(&keep, &kept, "kept.txt", "", 1, &[1; 32])
            .unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);

        // One device attaches while the other hard-deletes the item.
        a.attach_file(&gone, &late, "late.txt", "", 2, &[2; 32])
            .unwrap();
        b.set_item_binned(&gone, true).unwrap();
        b.delete_binned(&gone).unwrap();
        let fa = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let fb = b.pending_export(&dek).unwrap().unwrap();
        b.mark_persisted();
        a.apply_remote(&dek, &fb).unwrap();
        b.apply_remote(&dek, &fa).unwrap();
        assert!(a.get_item(&gone).is_none());
        assert!(a.files_to_purge().is_empty());
        assert_eq!(a.stored_file_ids(), vec![kept.clone(), late.clone()]);
        let _ = a.drain_events();

        // Too young to judge: its item may still be on its way.
        assert_eq!(a.mark_ownerless_files(0).unwrap(), 0);
        assert!(a.files_to_purge().is_empty());

        let steps = a.undo_count();
        assert_eq!(a.mark_ownerless_files(i64::MAX).unwrap(), 1);
        assert_eq!(a.files_to_purge(), vec![late.clone()]);
        assert_eq!(a.file_key(&late), None);
        assert_eq!(file_names(&a, &keep), vec!["kept.txt"]);
        assert!(a.drain_events().is_empty());
        // Idempotent, and not an undo step.
        assert_eq!(a.mark_ownerless_files(i64::MAX).unwrap(), 0);
        assert_eq!(a.undo_count(), steps);

        // The mark syncs, and the purge ends it like any other.
        let fa = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &fa).unwrap();
        assert_eq!(b.files_to_purge(), vec![late.clone()]);
        assert_eq!(b.forget_files(&[&late]).unwrap(), 1);
        assert_eq!(b.stored_file_ids(), vec![kept]);
    }

    #[test]
    fn files_converge_between_peers() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "sync me").unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);
        let _ = (a.drain_events(), b.drain_events());

        // A remote attach is one surgical event, not a resync.
        let (one, two) = (file_id(1), file_id(2));
        a.attach_file(&id, &one, "one.pdf", "application/pdf", 5, &[1; 32])
            .unwrap();
        let fa = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.apply_remote(&dek, &fa).unwrap();
        let events = b.drain_events();
        assert_eq!(events.len(), 1, "{events:?}");
        assert!(matches!(
            &events[0],
            AppEvent::ItemFilesChanged { id: eid, files } if eid == &id && files.len() == 1
        ));
        assert_eq!(b.file_key(&one), Some([1; 32]));
        assert_eq!(a.fingerprint(), b.fingerprint());

        // Concurrent attaches to one item both land.
        b.attach_file(&id, &two, "two.txt", "text/plain", 6, &[2; 32])
            .unwrap();
        a.rename_file(&one, "uno.pdf").unwrap();
        let fa = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let fb = b.pending_export(&dek).unwrap().unwrap();
        b.mark_persisted();
        a.apply_remote(&dek, &fb).unwrap();
        b.apply_remote(&dek, &fa).unwrap();
        assert_eq!(
            a.get_item(&id).unwrap().files,
            b.get_item(&id).unwrap().files
        );
        let mut names = file_names(&a, &id);
        names.sort();
        assert_eq!(names, vec!["two.txt", "uno.pdf"]);
        assert_eq!(a.fingerprint(), b.fingerprint());
        let _ = (a.drain_events(), b.drain_events());

        // A remote item arriving with a file carries it on the add.
        let fresh = a.add_item(LIST_INBOX, "new").unwrap();
        let three = file_id(3);
        a.attach_file(&fresh, &three, "three.txt", "", 7, &[3; 32])
            .unwrap();
        let fa = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.apply_remote(&dek, &fa).unwrap();
        assert!(b.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ItemAdded { id: eid, files, .. } if eid == &fresh && files.len() == 1
        )));

        // A remote hard delete takes the entries with the item.
        a.set_item_binned(&fresh, true).unwrap();
        a.delete_binned(&fresh).unwrap();
        let fa = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.apply_remote(&dek, &fa).unwrap();
        assert!(b.get_item(&fresh).is_none());
        assert_eq!(b.file_key(&three), None);
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert!(
            !b.drain_events()
                .iter()
                .any(|e| matches!(e, AppEvent::FullResync))
        );

        // A device booting from the synced state sees the attachments.
        let mut c = Doc::empty();
        c.apply_remote(&dek, &a.snapshot_blob(&dek).unwrap())
            .unwrap();
        assert_eq!(
            c.get_item(&id).unwrap().files,
            a.get_item(&id).unwrap().files
        );
        assert_eq!(c.fingerprint(), a.fingerprint());
    }

    #[test]
    fn set_and_clear_item_when() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "plan me").unwrap();
        assert_eq!(doc.get_item(&id).unwrap().when, None);
        let _ = doc.drain_events();

        // All-day.
        doc.set_item_when(&id, Some("2026-07-13")).unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().when.as_deref(),
            Some("2026-07-13")
        );
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemWhenChanged {
                when_zone: None,
                id: id.clone(),
                when: Some("2026-07-13".into()),
                open_index: None
            }]
        );

        // Timed, whitespace trimmed, minutes and hour bounds inclusive.
        doc.set_item_when(&id, Some("  2026-07-13T23:59 ")).unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().when.as_deref(),
            Some("2026-07-13T23:59")
        );
        doc.set_item_when(&id, Some("2026-07-13T00:00")).unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().when.as_deref(),
            Some("2026-07-13T00:00")
        );
        let _ = doc.drain_events();

        // Clearing deletes the key. The timed sets above defaulted a
        // duration, so the clear drops that too and says so.
        doc.set_item_when(&id, None).unwrap();
        let view = doc.get_item(&id).unwrap();
        assert_eq!(view.when, None);
        assert_eq!(view.duration, None);
        assert_eq!(
            doc.drain_events(),
            vec![
                AppEvent::ItemWhenChanged {
                    when_zone: None,
                    id: id.clone(),
                    when: None,
                    open_index: Some(0)
                },
                AppEvent::ItemDurationChanged {
                    id: id.clone(),
                    duration: None,
                },
            ]
        );
    }

    #[test]
    fn set_and_clear_item_duration() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "meeting").unwrap();
        assert_eq!(doc.get_item(&id).unwrap().duration, None);
        let _ = doc.drain_events();

        doc.set_item_when(&id, Some("2026-07-13T14:00")).unwrap();
        let _ = doc.drain_events();
        doc.set_item_duration(&id, Some(90)).unwrap();
        assert_eq!(doc.get_item(&id).unwrap().duration, Some(90));
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemDurationChanged {
                id: id.clone(),
                duration: Some(90),
            }]
        );

        // Bounds are inclusive; zero and over-a-year are rejected and
        // leave the doc untouched.
        doc.set_item_duration(&id, Some(1)).unwrap();
        doc.set_item_duration(&id, Some(MAX_DURATION_MINUTES))
            .unwrap();
        let _ = doc.drain_events();
        for bad in [0, MAX_DURATION_MINUTES + 1] {
            let err = doc.set_item_duration(&id, Some(bad)).unwrap_err();
            assert!(matches!(err, DocError::Invalid(_)), "{bad}: {err:?}");
        }
        assert_eq!(
            doc.get_item(&id).unwrap().duration,
            Some(MAX_DURATION_MINUTES)
        );
        assert!(doc.drain_events().is_empty());

        // Explicit clear deletes the key; `when` is untouched.
        doc.set_item_duration(&id, None).unwrap();
        let view = doc.get_item(&id).unwrap();
        assert_eq!(view.duration, None);
        assert_eq!(view.when.as_deref(), Some("2026-07-13T14:00"));
        // The year-long span was an event; without it the item is a
        // task again.
        assert_eq!(
            doc.drain_events(),
            vec![
                AppEvent::ItemDurationChanged {
                    id: id.clone(),
                    duration: None,
                },
                AppEvent::ItemEventChanged {
                    id: id.clone(),
                    event: false,
                },
            ]
        );
    }

    #[test]
    fn negative_or_oversized_raw_duration_reads_as_unset() {
        // `set_item_duration` takes a `u32`, so a negative value can only
        // arrive from another writer. The reader treats it as absent.
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "meeting").unwrap();
        let map = doc.find_item(&id).unwrap();
        for raw in [-5i64, 0, i64::from(MAX_DURATION_MINUTES) + 1, i64::MAX] {
            map.insert(KEY_DURATION, raw).unwrap();
            doc.inner.commit();
            assert_eq!(doc.get_item(&id).unwrap().duration, None, "{raw}");
        }
        map.insert(KEY_DURATION, 15i64).unwrap();
        doc.inner.commit();
        assert_eq!(doc.get_item(&id).unwrap().duration, Some(15));
    }

    #[test]
    fn timed_when_defaults_duration_when_none_is_set() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "meeting").unwrap();
        let _ = doc.drain_events();

        // All-day: no time, so no default length.
        doc.set_item_when(&id, Some("2026-07-13")).unwrap();
        assert_eq!(doc.get_item(&id).unwrap().duration, None);
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemWhenChanged {
                when_zone: None,
                id: id.clone(),
                when: Some("2026-07-13".into()),
                open_index: None
            }]
        );

        // Adding a time to an item with no length writes the default in
        // the same commit and reports it.
        doc.set_item_when(&id, Some("2026-07-13T14:00")).unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().duration,
            Some(DEFAULT_DURATION_MINUTES)
        );
        assert_eq!(
            doc.drain_events(),
            vec![
                AppEvent::ItemWhenChanged {
                    when_zone: None,
                    id: id.clone(),
                    when: Some("2026-07-13T14:00".into()),
                    open_index: None
                },
                AppEvent::ItemDurationChanged {
                    id: id.clone(),
                    duration: Some(DEFAULT_DURATION_MINUTES),
                },
            ]
        );

        // An existing length is left alone when the start moves.
        doc.set_item_duration(&id, Some(90)).unwrap();
        let _ = doc.drain_events();
        doc.set_item_when(&id, Some("2026-07-14T09:00")).unwrap();
        assert_eq!(doc.get_item(&id).unwrap().duration, Some(90));
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemWhenChanged {
                when_zone: None,
                id: id.clone(),
                when: Some("2026-07-14T09:00".into()),
                open_index: None
            }]
        );
    }

    #[test]
    fn clearing_when_clears_duration_but_all_day_keeps_it() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "meeting").unwrap();
        doc.set_item_when(&id, Some("2026-07-13T14:00")).unwrap();
        doc.set_item_duration(&id, Some(30)).unwrap();
        let _ = doc.drain_events();

        // Timed → all-day keeps the length (re-adding a time restores it).
        doc.set_item_when(&id, Some("2026-07-13")).unwrap();
        assert_eq!(doc.get_item(&id).unwrap().duration, Some(30));
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemWhenChanged {
                when_zone: None,
                id: id.clone(),
                when: Some("2026-07-13".into()),
                open_index: None
            }]
        );

        // Clearing `when` drops the duration in the same commit and says so.
        doc.set_item_when(&id, None).unwrap();
        let view = doc.get_item(&id).unwrap();
        assert_eq!(view.when, None);
        assert_eq!(view.duration, None);
        assert_eq!(
            doc.drain_events(),
            vec![
                AppEvent::ItemWhenChanged {
                    when_zone: None,
                    id: id.clone(),
                    when: None,
                    open_index: Some(0)
                },
                AppEvent::ItemDurationChanged {
                    id: id.clone(),
                    duration: None,
                },
            ]
        );

        // Clearing an already-clear `when` emits no duration event.
        doc.set_item_when(&id, None).unwrap();
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemWhenChanged {
                when_zone: None,
                id: id.clone(),
                when: None,
                open_index: None
            }]
        );
    }

    #[test]
    fn export_import_preserves_duration_and_drops_out_of_range() {
        let src = Doc::new().unwrap();
        let a = src.add_item(LIST_INBOX, "timed").unwrap();
        let _b = src.add_item(LIST_INBOX, "unset").unwrap();
        src.set_item_when(&a, Some("2026-09-12T14:00")).unwrap();
        src.set_item_duration(&a, Some(45)).unwrap();

        let export = src.export_json();
        let json = serde_json::to_string(&export).unwrap();
        assert_eq!(json.matches("\"duration\"").count(), 1);

        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();
        let imported: Vec<ItemView> = dst.iter_items().collect();
        let find = |t: &str| imported.iter().find(|i| i.text == t).unwrap();
        assert_eq!(find("timed").duration, Some(45));
        assert_eq!(find("unset").duration, None);

        let mut edited = export.clone();
        edited.items[0].duration = Some(0);
        let dst2 = Doc::new().unwrap();
        dst2.import_json(&edited).unwrap();
        assert!(dst2.iter_items().all(|i| i.duration.is_none()));
    }

    #[test]
    fn duration_converges_between_peers() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "sync me").unwrap();
        let seed = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let mut b = Doc::empty();
        b.apply_remote(&dek, &seed).unwrap();
        let _ = a.drain_events();
        let _ = b.drain_events();

        a.set_item_when(&id, Some("2026-11-05T09:30")).unwrap();
        a.set_item_duration(&id, Some(120)).unwrap();
        let frame = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &frame).unwrap();
        assert_eq!(b.get_item(&id).unwrap().duration, Some(120));
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert!(b.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ItemDurationChanged { id: eid, duration: Some(120) } if eid == &id
        )));

        // A remote clear of `when` carries the duration clear with it.
        a.set_item_when(&id, None).unwrap();
        let frame = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &frame).unwrap();
        assert_eq!(b.get_item(&id).unwrap().duration, None);
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert!(b.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ItemDurationChanged { id: eid, duration: None } if eid == &id
        )));
    }

    fn place(label: &str, coords: Option<(f64, f64)>) -> Place {
        Place {
            label: label.to_string(),
            lat: coords.map(|c| c.0),
            lon: coords.map(|c| c.1),
            address: None,
            reference: None,
        }
    }

    #[test]
    fn set_and_clear_item_place() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "dinner").unwrap();
        assert_eq!(doc.get_item(&id).unwrap().place, None);
        let _ = doc.drain_events();

        // Label-only is a complete place.
        doc.set_item_place(&id, Some(&place("  Luigi's  ", None)))
            .unwrap();
        let got = doc.get_item(&id).unwrap().place.unwrap();
        assert_eq!(got, place("Luigi's", None));
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemPlaceChanged {
                id: id.clone(),
                place: Some(place("Luigi's", None)),
            }]
        );

        // Coordinates plus the optional details round-trip, trimmed, with
        // empty optionals dropped.
        let full = Place {
            label: "Luigi's".into(),
            lat: Some(-33.8688),
            lon: Some(151.2093),
            address: Some(" 1 George St, Sydney ".into()),
            reference: Some("".into()),
        };
        doc.set_item_place(&id, Some(&full)).unwrap();
        let got = doc.get_item(&id).unwrap().place.unwrap();
        assert_eq!(got.lat, Some(-33.8688));
        assert_eq!(got.lon, Some(151.2093));
        assert_eq!(got.address.as_deref(), Some("1 George St, Sydney"));
        assert_eq!(got.reference, None);
        let _ = doc.drain_events();

        // Clear deletes the key.
        doc.set_item_place(&id, None).unwrap();
        assert_eq!(doc.get_item(&id).unwrap().place, None);
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemPlaceChanged {
                id: id.clone(),
                place: None,
            }]
        );
    }

    #[test]
    fn set_item_place_rejects_invalid_values() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "x").unwrap();
        doc.set_item_place(&id, Some(&place("Home", Some((1.0, 2.0)))))
            .unwrap();
        let _ = doc.drain_events();
        let long = "x".repeat(MAX_PLACE_LABEL_CHARS + 1);
        let bad = [
            place("", None),
            place("   ", None),
            place(&long, None),
            place("Pole", Some((90.5, 0.0))),
            place("Far", Some((0.0, -180.5))),
            place("NaN", Some((f64::NAN, 0.0))),
            place("Inf", Some((0.0, f64::INFINITY))),
            Place {
                lon: None,
                ..place("Half", Some((1.0, 1.0)))
            },
            Place {
                address: Some("y".repeat(MAX_PLACE_DETAIL_CHARS + 1)),
                ..place("Long address", None)
            },
        ];
        for p in &bad {
            let err = doc.set_item_place(&id, Some(p)).unwrap_err();
            assert!(matches!(err, DocError::Invalid(_)), "{p:?}: {err:?}");
        }
        // The doc is untouched by any of them.
        assert_eq!(
            doc.get_item(&id).unwrap().place,
            Some(place("Home", Some((1.0, 2.0))))
        );
        assert!(doc.drain_events().is_empty());
        // Boundaries are inclusive.
        doc.set_item_place(&id, Some(&place("Edge", Some((-90.0, 180.0)))))
            .unwrap();
        assert_eq!(doc.get_item(&id).unwrap().place.unwrap().lon, Some(180.0));
    }

    #[test]
    fn malformed_raw_place_reads_as_unset() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "x").unwrap();
        let map = doc.find_item(&id).unwrap();
        let map_of = |pairs: Vec<(&str, LoroValue)>| {
            LoroValue::Map(
                pairs
                    .into_iter()
                    .map(|(k, v)| (k.to_string(), v))
                    .collect::<Vec<_>>()
                    .into(),
            )
        };
        for garbage in [
            LoroValue::String("Luigi's".to_string().into()),
            map_of(vec![("lat", 1.0.into()), ("lon", 2.0.into())]),
            map_of(vec![("label", "".into())]),
            map_of(vec![("label", "Half".into()), ("lat", 1.0.into())]),
            map_of(vec![
                ("label", "Far".into()),
                ("lat", 91.0.into()),
                ("lon", 0.0.into()),
            ]),
        ] {
            map.insert(KEY_PLACE, garbage).unwrap();
            doc.inner.commit();
            assert_eq!(doc.get_item(&id).unwrap().place, None);
        }
        // An integer coordinate from a lax writer still reads.
        map.insert(
            KEY_PLACE,
            map_of(vec![
                ("label", "Int".into()),
                ("lat", 10i64.into()),
                ("lon", 20i64.into()),
            ]),
        )
        .unwrap();
        doc.inner.commit();
        assert_eq!(
            doc.get_item(&id).unwrap().place,
            Some(place("Int", Some((10.0, 20.0))))
        );
    }

    #[test]
    fn export_import_preserves_place_and_drops_invalid() {
        let src = Doc::new().unwrap();
        let a = src.add_item(LIST_INBOX, "placed").unwrap();
        let _b = src.add_item(LIST_INBOX, "unset").unwrap();
        src.set_item_place(&a, Some(&place("Gym", Some((51.5, -0.12)))))
            .unwrap();

        let export = src.export_json();
        let json = serde_json::to_string(&export).unwrap();
        assert_eq!(json.matches("\"place\"").count(), 1);
        assert!(json.contains("\"label\":\"Gym\""));

        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();
        let imported: Vec<ItemView> = dst.iter_items().collect();
        let find = |t: &str| imported.iter().find(|i| i.text == t).unwrap();
        assert_eq!(
            find("placed").place,
            Some(place("Gym", Some((51.5, -0.12))))
        );
        assert_eq!(find("unset").place, None);

        let mut edited = export.clone();
        edited.items[0].place = Some(place("", None));
        let dst2 = Doc::new().unwrap();
        dst2.import_json(&edited).unwrap();
        assert!(dst2.iter_items().all(|i| i.place.is_none()));
    }

    #[test]
    fn place_suggestions_dedupe_rank_and_skip_the_bin() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        let c = doc.add_item(LIST_INBOX, "c").unwrap();
        let d = doc.add_item(LIST_INBOX, "d").unwrap();
        doc.set_item_place(&a, Some(&place("gym", None))).unwrap();
        doc.set_item_place(&b, Some(&place("Gym", Some((-33.8688, 151.2093)))))
            .unwrap();
        doc.set_item_place(&c, Some(&place("Home", None))).unwrap();
        doc.set_item_place(&d, Some(&place("Secret", None)))
            .unwrap();
        doc.set_item_binned(&d, true).unwrap();
        // Planning around Home makes it the newest use.
        doc.set_item_when(&c, Some("2099-01-01")).unwrap();

        let got = crate::places::place_suggestions([&doc], "", 0);
        let labels: Vec<&str> = got.iter().map(|s| s.place.label.as_str()).collect();
        assert_eq!(labels, ["Home", "Gym"]);
        assert_eq!(got[1].count, 2);
        assert_eq!(got[1].place.lat, Some(-33.8688));
        assert_eq!(
            crate::places::place_suggestions([&doc], "gy", 0)
                .iter()
                .map(|s| s.place.label.as_str())
                .collect::<Vec<_>>(),
            ["Gym"]
        );
    }

    #[test]
    fn place_alerts_are_a_set_of_item_ids() {
        let doc = Doc::new().unwrap();
        let _ = doc.drain_events();
        assert!(!doc.has_place_alert("a"));
        doc.set_place_alert("a", true).unwrap();
        doc.set_place_alert("a", true).unwrap();
        doc.set_place_alert("b", true).unwrap();
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::PlaceAlertsChanged, AppEvent::PlaceAlertsChanged]
        );
        let mut ids = doc.place_alert_ids();
        ids.sort();
        assert_eq!(ids, ["a", "b"]);
        doc.set_place_alert("a", false).unwrap();
        doc.set_place_alert("zzz", false).unwrap();
        assert_eq!(doc.place_alert_ids(), ["b"]);
        assert_eq!(doc.drain_events(), vec![AppEvent::PlaceAlertsChanged]);
    }

    #[test]
    fn place_converges_between_peers_as_one_value() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "sync me").unwrap();
        let seed = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let mut b = Doc::empty();
        b.apply_remote(&dek, &seed).unwrap();
        let _ = a.drain_events();
        let _ = b.drain_events();

        let luigis = Place {
            address: Some("1 George St".into()),
            reference: Some("osm:node/1".into()),
            ..place("Luigi's", Some((-33.8688, 151.2093)))
        };
        a.set_item_place(&id, Some(&luigis)).unwrap();
        let frame = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &frame).unwrap();
        assert_eq!(b.get_item(&id).unwrap().place.as_ref(), Some(&luigis));
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert!(b.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ItemPlaceChanged { id: eid, place: Some(p) } if eid == &id && p == &luigis
        )));

        // Concurrent writes resolve to one whole place, never a label from
        // one side with coordinates from the other.
        let home = place("Home", Some((1.0, 1.0)));
        let work = place("Work", None);
        a.set_item_place(&id, Some(&home)).unwrap();
        b.set_item_place(&id, Some(&work)).unwrap();
        let fa = a.pending_export(&dek).unwrap().unwrap();
        let fb = b.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &fa).unwrap();
        a.apply_remote(&dek, &fb).unwrap();
        let got = a.get_item(&id).unwrap().place.unwrap();
        assert_eq!(got, b.get_item(&id).unwrap().place.unwrap());
        assert!(got == home || got == work, "{got:?}");
    }

    #[test]
    fn set_item_when_rejects_malformed_values() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "task").unwrap();
        let _ = doc.drain_events();

        for bad in [
            "2026-07-13T14:00:00",                         // seconds
            "2026-07-13T14:00Z",                           // UTC marker
            "2026-07-13T14:00+10:00",                      // offset
            "2026-07-13T14:00[Europe/Atlantis]",           // zone the tzdb lacks
            "2026-07-13T14:00[Europe/Lon don]",            // malformed zone
            "2026-07-13T14:00[]",                          // empty zone
            "2026-07-13[Australia/Melbourne]",             // zone on an all-day value
            "2026-07-13T14:00+10:00[Australia/Melbourne]", // offset beside the zone
            "2026-07-13T24:00",                            // hour out of range
            "2026-07-13T14:60",                            // minute out of range
            "2026-07-13T9:00",                             // single-digit hour
            "2026-07-13t14:00",                            // lowercase separator
            "2026-07-13 14:00",                            // space separator
            "2026-07-13T14.00",                            // wrong time separator
            "2026-07-13T",                                 // dangling separator
            "2027-02-29T10:00",                            // invalid date, valid time
            "2026-13-01",                                  // invalid all-day
            "1752566400000",                               // unix millis
            "",
        ] {
            let err = doc.set_item_when(&id, Some(bad)).unwrap_err();
            assert!(
                matches!(err, DocError::Invalid(_)),
                "expected Invalid for {bad:?}, got {err:?}"
            );
        }
        assert_eq!(doc.get_item(&id).unwrap().when, None);
        assert!(doc.drain_events().is_empty());

        // Leap day accepted with a time, too.
        doc.set_item_when(&id, Some("2028-02-29T08:30")).unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().when.as_deref(),
            Some("2028-02-29T08:30")
        );
    }

    #[test]
    fn when_suggestion_is_set_declined_and_validated() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "dentist friday").unwrap();
        doc.drain_events();
        assert_eq!(doc.get_item(&id).unwrap().when_suggested, None);

        doc.set_item_when_suggested(&id, Some(" 2026-11-06T08:30 "))
            .unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().when_suggested.as_deref(),
            Some("2026-11-06T08:30")
        );
        // A suggestion is not a plan: no `when`, no duration.
        assert_eq!(doc.get_item(&id).unwrap().when, None);
        assert_eq!(doc.get_item(&id).unwrap().duration, None);
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemWhenSuggestedChanged {
                id: id.clone(),
                when_suggested: Some("2026-11-06T08:30".into()),
            }]
        );

        // The same value again changes nothing and says nothing.
        doc.set_item_when_suggested(&id, Some("2026-11-06T08:30"))
            .unwrap();
        assert!(doc.drain_events().is_empty());

        // Declined: the key goes, and nothing else is recorded.
        doc.set_item_when_suggested(&id, None).unwrap();
        assert_eq!(doc.get_item(&id).unwrap().when_suggested, None);
        assert_eq!(
            doc.drain_events(),
            vec![AppEvent::ItemWhenSuggestedChanged {
                id: id.clone(),
                when_suggested: None,
            }]
        );

        let err = doc
            .set_item_when_suggested(&id, Some("friday"))
            .unwrap_err();
        assert!(matches!(err, DocError::Invalid(_)));
        assert!(doc.drain_events().is_empty());
    }

    #[test]
    fn accepting_a_when_suggestion_moves_it_into_when() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "dentist friday 8:30").unwrap();
        assert!(!doc.accept_item_when_suggestion(&id).unwrap());

        doc.set_item_when_suggested(&id, Some("2026-11-06T08:30"))
            .unwrap();
        doc.drain_events();
        assert!(doc.accept_item_when_suggestion(&id).unwrap());
        let view = doc.get_item(&id).unwrap();
        assert_eq!(view.when.as_deref(), Some("2026-11-06T08:30"));
        assert_eq!(view.when_suggested, None);
        assert_eq!(view.duration, Some(DEFAULT_DURATION_MINUTES));
        assert_eq!(
            doc.drain_events(),
            vec![
                AppEvent::ItemWhenChanged {
                    when_zone: None,
                    id: id.clone(),
                    when: Some("2026-11-06T08:30".into()),
                    open_index: None
                },
                AppEvent::ItemDurationChanged {
                    id: id.clone(),
                    duration: Some(DEFAULT_DURATION_MINUTES),
                },
                AppEvent::ItemWhenSuggestedChanged {
                    id: id.clone(),
                    when_suggested: None,
                },
            ]
        );
    }

    #[test]
    fn setting_a_when_answers_a_pending_suggestion() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "dentist friday").unwrap();
        doc.set_item_when_suggested(&id, Some("2026-11-06"))
            .unwrap();
        doc.set_item_when(&id, Some("2026-12-01")).unwrap();
        let view = doc.get_item(&id).unwrap();
        assert_eq!(view.when.as_deref(), Some("2026-12-01"));
        assert_eq!(view.when_suggested, None);

        // Clearing a date leaves a suggestion written since alone.
        doc.set_item_when(&id, None).unwrap();
        doc.set_item_when_suggested(&id, Some("2026-11-06"))
            .unwrap();
        doc.set_item_when(&id, None).unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().when_suggested.as_deref(),
            Some("2026-11-06")
        );
    }

    #[test]
    fn when_suggestion_syncs_and_survives_export_import() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "dentist friday").unwrap();
        let seed = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let mut b = Doc::empty();
        b.apply_remote(&dek, &seed).unwrap();
        let _ = b.drain_events();

        a.set_item_when_suggested(&id, Some("2026-11-06")).unwrap();
        let frame = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &frame).unwrap();
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert_eq!(
            b.get_item(&id).unwrap().when_suggested.as_deref(),
            Some("2026-11-06")
        );
        assert!(b.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ItemWhenSuggestedChanged { id: eid, when_suggested: Some(w) }
                if eid == &id && w == "2026-11-06"
        )));

        let export = a.export_json();
        let item = export.items.iter().find(|i| i.id == id).unwrap();
        assert_eq!(item.when_suggested.as_deref(), Some("2026-11-06"));
        let copy = Doc::new().unwrap();
        copy.import_json(&export).unwrap();
        assert!(
            copy.all_items()
                .iter()
                .any(|i| i.when_suggested.as_deref() == Some("2026-11-06"))
        );
    }

    #[test]
    fn a_zoned_when_reads_as_device_wall_time() {
        crate::zone::set_thread_device_zone(Some("Europe/Paris"));
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "call").unwrap();
        let _ = doc.drain_events();

        doc.set_item_when(&id, Some("2026-07-13T14:00[Europe/London]"))
            .unwrap();
        let view = doc.get_item(&id).unwrap();
        assert_eq!(view.when.as_deref(), Some("2026-07-13T15:00"));
        assert_eq!(view.when_zone(), Some("Europe/London"));
        assert_eq!(view.when_stored(), Some("2026-07-13T14:00[Europe/London]"));
        // Timed, so it took the default duration like any timed value.
        assert_eq!(view.duration, Some(DEFAULT_DURATION_MINUTES));
        assert!(doc.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ItemWhenChanged { when: Some(w), when_zone: Some(z), .. }
                if w == "2026-07-13T15:00" && z == "Europe/London"
        )));

        // The same register on a device elsewhere: another wall time,
        // another day even, one instant.
        crate::zone::set_thread_device_zone(Some("Australia/Melbourne"));
        assert_eq!(
            doc.get_item(&id).unwrap().when.as_deref(),
            Some("2026-07-13T23:00")
        );
        crate::zone::set_thread_device_zone(None);
    }

    #[test]
    fn a_local_write_keeps_the_zone_and_moves_the_instant() {
        crate::zone::set_thread_device_zone(Some("Europe/Paris"));
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "call").unwrap();
        doc.set_item_when(&id, Some("2026-07-13T14:00[Europe/London]"))
            .unwrap();

        // A client that knows only local wall time drags it to 17:30.
        doc.set_item_when(&id, Some("2026-07-14T17:30")).unwrap();
        let view = doc.get_item(&id).unwrap();
        assert_eq!(view.when.as_deref(), Some("2026-07-14T17:30"));
        assert_eq!(view.when_stored(), Some("2026-07-14T16:30[Europe/London]"));

        // All-day has no zone to keep; a time after that is floating.
        doc.set_item_when(&id, Some("2026-07-14")).unwrap();
        assert_eq!(doc.get_item(&id).unwrap().when_zone(), None);
        doc.set_item_when(&id, Some("2026-07-14T09:00")).unwrap();
        let view = doc.get_item(&id).unwrap();
        assert_eq!(view.when_stored(), Some("2026-07-14T09:00"));
        assert_eq!(view.when_zoned, None);
        crate::zone::set_thread_device_zone(None);
    }

    #[test]
    fn set_item_when_zone_pins_repins_and_unpins() {
        crate::zone::set_thread_device_zone(Some("Europe/Paris"));
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "call").unwrap();

        // No time, no zone.
        assert!(matches!(
            doc.set_item_when_zone(&id, Some("Europe/London")),
            Err(DocError::Invalid(_))
        ));
        doc.set_item_when(&id, Some("2026-07-13")).unwrap();
        assert!(matches!(
            doc.set_item_when_zone(&id, Some("Europe/London")),
            Err(DocError::Invalid(_))
        ));

        doc.set_item_when(&id, Some("2026-07-13T14:00")).unwrap();
        assert!(matches!(
            doc.set_item_when_zone(&id, Some("Europe/Atlantis")),
            Err(DocError::Invalid(_))
        ));
        // Unpinning a floating value is nothing.
        let _ = doc.drain_events();
        doc.set_item_when_zone(&id, None).unwrap();
        assert!(doc.drain_events().is_empty());

        // Pinning keeps the digits: 14:00 becomes 14:00 in London.
        doc.set_item_when_zone(&id, Some("Europe/London")).unwrap();
        let view = doc.get_item(&id).unwrap();
        assert_eq!(view.when_stored(), Some("2026-07-13T14:00[Europe/London]"));
        assert_eq!(view.when.as_deref(), Some("2026-07-13T15:00"));

        // So does re-pinning.
        doc.set_item_when_zone(&id, Some("America/New_York"))
            .unwrap();
        let view = doc.get_item(&id).unwrap();
        assert_eq!(
            view.when_stored(),
            Some("2026-07-13T14:00[America/New_York]")
        );
        assert_eq!(view.when.as_deref(), Some("2026-07-13T20:00"));

        // Unpinning keeps what the device shows.
        doc.set_item_when_zone(&id, None).unwrap();
        let view = doc.get_item(&id).unwrap();
        assert_eq!(view.when_stored(), Some("2026-07-13T20:00"));
        assert_eq!(view.when_zoned, None);
        crate::zone::set_thread_device_zone(None);
    }

    #[test]
    fn a_zoned_when_survives_copy_export_and_devices_agree_on_the_hash() {
        crate::zone::set_thread_device_zone(Some("Europe/Paris"));
        let src = Doc::new().unwrap();
        let id = src.add_item(LIST_INBOX, "call").unwrap();
        src.set_item_when(&id, Some("2026-07-13T14:00[Europe/London]"))
            .unwrap();

        let copy = src.duplicate_item(&id).unwrap();
        assert_eq!(
            src.get_item(&copy).unwrap().when_stored(),
            Some("2026-07-13T14:00[Europe/London]")
        );

        let export = src.export_json();
        let json = serde_json::to_string(&export).unwrap();
        assert!(json.contains("2026-07-13T14:00[Europe/London]"));
        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();
        assert!(
            dst.iter_items()
                .all(|i| { i.when_stored() == Some("2026-07-13T14:00[Europe/London]") })
        );

        // The fingerprint is over the register, not the local view.
        let here = src.fingerprint();
        crate::zone::set_thread_device_zone(Some("Asia/Tokyo"));
        assert_eq!(src.fingerprint(), here);
        crate::zone::set_thread_device_zone(None);
    }

    #[test]
    fn a_zone_this_device_lacks_shows_its_digits_and_keeps_its_id() {
        crate::zone::set_thread_device_zone(Some("Europe/Paris"));
        // Arrives by import: written on a device with newer tzdata.
        let src = Doc::new().unwrap();
        let id = src.add_item(LIST_INBOX, "call").unwrap();
        src.set_item_when(&id, Some("2026-07-13T14:00")).unwrap();
        let mut export = src.export_json();
        export.items[0].when = Some("2026-07-13T14:00[Europe/Atlantis]".into());
        let doc = Doc::new().unwrap();
        doc.import_json(&export).unwrap();
        let item = doc.iter_items().next().unwrap();
        assert_eq!(item.when.as_deref(), Some("2026-07-13T14:00"));
        assert_eq!(item.when_zone(), Some("Europe/Atlantis"));

        // A local edit keeps the id rather than dropping it.
        doc.set_item_when(&item.id, Some("2026-07-13T16:00"))
            .unwrap();
        assert_eq!(
            doc.get_item(&item.id).unwrap().when_stored(),
            Some("2026-07-13T16:00[Europe/Atlantis]")
        );
        crate::zone::set_thread_device_zone(None);
    }

    #[test]
    fn a_suggestion_takes_no_zone() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "call").unwrap();
        assert!(matches!(
            doc.set_item_when_suggested(&id, Some("2026-07-13T14:00[Europe/London]")),
            Err(DocError::Invalid(_))
        ));
    }

    #[test]
    fn export_import_preserves_when_and_skips_it_when_unset() {
        let src = Doc::new().unwrap();
        let a = src.add_item(LIST_INBOX, "timed").unwrap();
        let b = src.add_item(LIST_INBOX, "all day").unwrap();
        let _c = src.add_item(LIST_INBOX, "unset").unwrap();
        src.set_item_when(&a, Some("2026-09-12T14:00")).unwrap();
        src.set_item_when(&b, Some("2026-09-12")).unwrap();

        let export = src.export_json();
        let json = serde_json::to_string(&export).unwrap();
        // Exactly the two set values appear; the unset item carries no key.
        assert_eq!(json.matches("\"when\"").count(), 2);

        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();
        let imported: Vec<ItemView> = dst.iter_items().collect();
        let find = |t: &str| imported.iter().find(|i| i.text == t).unwrap();
        assert_eq!(find("timed").when.as_deref(), Some("2026-09-12T14:00"));
        assert_eq!(find("all day").when.as_deref(), Some("2026-09-12"));
        assert_eq!(find("unset").when, None);

        // A malformed value in a hand-edited dump is dropped, not fatal.
        let mut edited = export.clone();
        edited.items[0].when = Some("2026-09-12T14:00:00".into());
        let dst2 = Doc::new().unwrap();
        dst2.import_json(&edited).unwrap();
        assert!(
            dst2.iter_items()
                .all(|i| i.when.is_none() || i.text == "all day")
        );
    }

    #[test]
    fn duplicate_copies_the_fields_and_sits_after_the_original() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let a = doc.add_item(&l, "a").unwrap();
        let b = doc.add_item(&l, "b").unwrap();
        doc.set_item_lifecycle(&a, ItemLifecycle::Todo).unwrap();
        doc.set_item_when(&a, Some("2026-11-20T09:30")).unwrap();
        doc.set_item_duration(&a, Some(45)).unwrap();
        doc.set_item_place(&a, Some(&place("Cafe", Some((-33.8, 151.2)))))
            .unwrap();
        doc.set_item_when_suggested(&b, Some("2026-11-21")).unwrap();
        doc.apply_notes_delta(
            &a,
            &[NotesDeltaOp::Insert {
                insert: "bring the form".into(),
            }],
        )
        .unwrap();
        doc.add_to_focus(&a, 0).unwrap();

        let copy = doc.duplicate_item(&a).unwrap();
        assert_eq!(
            doc.open_item_ids(&l),
            vec![a.clone(), copy.clone(), b.clone()]
        );
        let (from, to) = (doc.get_item(&a).unwrap(), doc.get_item(&copy).unwrap());
        assert_eq!(to.text, "a");
        assert_eq!(to.state, WorkflowState::Todo);
        assert_eq!(to.notes, "bring the form");
        assert_eq!(to.when, from.when);
        assert_eq!(to.duration, Some(45));
        assert_eq!(to.place, from.place);
        // The star is the original's alone.
        assert_eq!(doc.focus_refs().len(), 1);

        // A pending suggestion is not copied.
        let plain = doc.duplicate_item(&b).unwrap();
        assert_eq!(doc.get_item(&plain).unwrap().when_suggested, None);
    }

    #[test]
    fn duplicate_of_a_closed_item_is_open_and_a_binned_one_is_refused() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        doc.set_item_done(&a, true).unwrap();
        let copy = doc.duplicate_item(&a).unwrap();
        assert_eq!(doc.get_item(&copy).unwrap().state, WorkflowState::Backlog);
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![b.clone(), copy]);

        doc.set_item_binned(&b, true).unwrap();
        assert!(matches!(doc.duplicate_item(&b), Err(DocError::Invalid(_))));
        assert!(matches!(
            doc.duplicate_item("nope"),
            Err(DocError::ItemNotFound(_))
        ));
    }

    #[test]
    fn when_converges_between_peers() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "sync me").unwrap();
        let seed = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let mut b = Doc::empty();
        b.apply_remote(&dek, &seed).unwrap();
        let _ = a.drain_events();
        let _ = b.drain_events();

        a.set_item_when(&id, Some("2026-11-05T09:30")).unwrap();
        let frame = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &frame).unwrap();

        assert_eq!(
            b.get_item(&id).unwrap().when.as_deref(),
            Some("2026-11-05T09:30")
        );
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert!(b.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ItemWhenChanged { id: eid, when: Some(w), open_index: None, .. } if eid == &id && w == "2026-11-05T09:30"
        )));

        a.set_item_when(&id, None).unwrap();
        let frame = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &frame).unwrap();
        assert_eq!(b.get_item(&id).unwrap().when, None);
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert!(b.drain_events().iter().any(|e| matches!(
            e,
            AppEvent::ItemWhenChanged { id: eid, when: None, open_index: Some(0), .. } if eid == &id
        )));
    }

    #[test]
    fn import_json_preserves_per_list_order() {
        let src = Doc::new().unwrap();
        let l = src.add_list("Ordered").unwrap();
        let x = src.add_item(&l, "x").unwrap();
        let _y = src.add_item(&l, "y").unwrap();
        let _z = src.add_item(&l, "z").unwrap();
        // Reorder so array order != creation order.
        src.move_item(&x, &l, 2).unwrap();
        let src_texts: Vec<String> = src
            .items_in_list(&l, true)
            .into_iter()
            .map(|i| i.text)
            .collect();
        assert_eq!(src_texts, vec!["y", "z", "x"]);

        let dst = Doc::new().unwrap();
        dst.import_json(&src.export_json()).unwrap();
        let dst_list = dst.all_lists()[0].id.clone();
        let dst_texts: Vec<String> = dst
            .items_in_list(&dst_list, true)
            .into_iter()
            .map(|i| i.text)
            .collect();
        assert_eq!(dst_texts, src_texts, "array order carries the ordering");
    }

    #[test]
    fn import_json_is_additive_existing_content_untouched() {
        let dst = Doc::new().unwrap();
        let local_list = dst.add_list("LocalKeep").unwrap();
        let local_item = dst.add_item(LIST_INBOX, "local-main").unwrap();
        let _ = dst.add_item(&local_list, "local-other").unwrap();

        let src = Doc::new().unwrap();
        let _ = src.add_list("Imported").unwrap();
        let _ = src.add_item(LIST_INBOX, "src-main").unwrap();
        let export = src.export_json();

        dst.import_json(&export).unwrap();

        // Pre-existing list and item still present, untouched.
        assert!(dst.get_item(&local_item).is_some());
        let names: Vec<String> = dst.all_lists().into_iter().map(|l| l.name).collect();
        assert!(names.contains(&"LocalKeep".to_string()));
        assert!(names.contains(&"Imported".to_string()));
        assert_eq!(names.len(), 2);

        // Both `src-main` and `local-main` open in main.
        let main_texts: Vec<String> = dst
            .iter_items()
            .filter(|i| i.list_id == LIST_INBOX)
            .map(|i| i.text)
            .collect();
        assert!(main_texts.contains(&"local-main".to_string()));
        assert!(main_texts.contains(&"src-main".to_string()));
    }

    #[test]
    fn import_json_orphan_items_fall_back_to_main() {
        // Hand-crafted export with an item pointing at a list_id that
        // isn't in `lists` — same orphan handling as a deleted source
        // list. Should land in main, not silently dropped.
        let export = JsonExport {
            version: 1,
            settings: ExportSettings { inbox_view: None },
            lists: vec![ExportList {
                id: LIST_INBOX.to_string(),
                name: INBOX_NAME.to_string(),
                icon: None,
                view: None,
                archived_at: None,
                created_at: None,
                builtin: true,
                parent: None,
            }],
            items: vec![ExportItem {
                id: "orphan-id".to_string(),
                text: "stranded".to_string(),
                notes: String::new(),
                list_id: "no-such-list".to_string(),
                lifecycle: ExportLifecycle {
                    state: "backlog".to_string(),
                    at: 1_700_000_000_000,
                    from_state: None,
                },
                when: None,
                when_suggested: None,
                event: false,
                duration: None,
                place: None,
                created_at: 1_700_000_000_000,
                created_by: None,
                assignee: None,
                subtasks: Vec::new(),
                files: Vec::new(),
                started_at: None,
                done_at: None,
                binned_at: None,
                inbox_at: None,
            }],
            focus: vec![],
        };

        let dst = Doc::new().unwrap();
        let summary = dst.import_json(&export).unwrap();
        assert_eq!(summary.items_added, 1);
        assert_eq!(summary.lists_added, 0);

        let items: Vec<ItemView> = dst.iter_items().collect();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].text, "stranded");
        assert_eq!(items[0].list_id, LIST_INBOX);
    }

    #[test]
    fn import_json_str_round_trips_through_serde() {
        let src = Doc::new().unwrap();
        let l = src.add_list("Roundtrip").unwrap();
        let _ = src.add_item(&l, "via-string").unwrap();
        let json = src.export_json_string();

        let dst = Doc::new().unwrap();
        let summary = dst.import_json_str(&json).unwrap();
        assert_eq!(summary.lists_added, 1);
        assert_eq!(summary.items_added, 1);
    }

    #[test]
    fn import_json_rejects_unknown_version() {
        let export = JsonExport {
            version: 99,
            settings: ExportSettings { inbox_view: None },
            lists: vec![],
            items: vec![],
            focus: vec![],
        };
        let dst = Doc::new().unwrap();
        let err = dst.import_json(&export).unwrap_err();
        assert!(matches!(err, DocError::Invalid(_)));
    }

    #[test]
    fn import_json_emits_item_added_events() {
        let src = Doc::new().unwrap();
        let _ = src.add_item(LIST_INBOX, "e1").unwrap();
        let _ = src.add_item(LIST_INBOX, "e2").unwrap();
        let export = src.export_json();

        let dst = Doc::new().unwrap();
        let _ = dst.drain_events();
        dst.import_json(&export).unwrap();

        let evs = dst.drain_events();
        let added: Vec<&str> = evs
            .iter()
            .filter_map(|e| match e {
                AppEvent::ItemAdded { text, .. } => Some(text.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(added.len(), 2);
        assert!(added.contains(&"e1"));
        assert!(added.contains(&"e2"));
    }

    #[test]
    fn apply_remote_emits_settings_changed_for_peer_toggle() {
        let dek = Dek::generate();
        let a = Doc::new().unwrap();
        let mut b = Doc::new().unwrap();

        a.set_calendar_doc_hidden("other-doc", true).unwrap();
        let blob = a.pending_export(&dek).unwrap().unwrap();

        b.apply_remote(&dek, &blob).unwrap();

        assert_eq!(
            b.get_settings().calendar_hidden_docs,
            vec!["other-doc".to_string()]
        );
        assert!(matches!(
            b.drain_events().as_slice(),
            [AppEvent::SettingsChanged { calendar_hidden_docs, .. }]
                if calendar_hidden_docs == &["other-doc".to_string()]
        ));
    }

    #[test]
    fn export_snapshot_bytes_roundtrips_through_loro_import() {
        // Backup story: bytes from `export_snapshot_bytes` reconstruct
        // the same logical state when imported into a fresh Loro doc.
        let doc = Doc::new().unwrap();
        let other = doc.add_list("Other").unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let _ = doc.add_item(&other, "b").unwrap();
        doc.set_item_done(&a, true).unwrap();

        let bytes = doc.export_snapshot_bytes().unwrap();
        assert!(!bytes.is_empty());

        let restored_inner = LoroDoc::new();
        restored_inner.import(&bytes).unwrap();
        let undo = Mutex::new(make_undo_manager(&restored_inner));
        let diff_capture = Arc::new(Mutex::new(DiffCapture::default()));
        let _diff_sub = restored_inner.subscribe_root(make_diff_subscriber(diff_capture.clone()));
        let restored = Doc {
            inner: restored_inner,
            last_persisted_vv: VersionVector::default(),
            item_index: Mutex::new(ProjectionIndex::default()),
            file_index: Mutex::new(FileIndex::default()),
            events: Mutex::new(VecDeque::new()),
            undo,
            diff_capture,
            notes_shadows: Mutex::new(HashMap::new()),
            search: Mutex::new(SearchIndex::new()),
            _diff_sub,
            author: None,
            personal: false,
        };
        restored.rebuild_index();

        // Fingerprint is the canonical "logical-equality" hash used
        // throughout the test suite to assert convergence — same hash
        // ⇒ same doc.
        assert_eq!(doc.fingerprint(), restored.fingerprint());
    }

    #[test]
    fn oplog_replay_rebuilds_item_index() {
        let source = Doc::new().unwrap();
        let l = source.add_list("L").unwrap();
        let id = source.add_item(&l, "replayed").unwrap();
        let updates = source.export_updates_after_bytes(&[]).unwrap();

        let mut restored = Doc::empty();
        restored.import_oplog_updates(&updates).unwrap();
        restored.move_item(&id, &l, 0).unwrap();

        assert_eq!(restored.get_item(&id).unwrap().text, "replayed");
    }

    #[test]
    fn deferred_oplog_replay_rebuilds_once_and_stays_silent() {
        let source = Doc::new().unwrap();
        let first = source.add_item(LIST_INBOX, "first").unwrap();
        let first_updates = source.export_updates_after_bytes(&[]).unwrap();
        let after_first = source.oplog_vv_bytes();
        let second = source.add_item(LIST_INBOX, "second").unwrap();
        let second_updates = source.export_updates_after_bytes(&after_first).unwrap();

        let mut restored = Doc::empty();
        restored.replay_oplog_update(&first_updates).unwrap();
        restored.replay_oplog_update(&second_updates).unwrap();
        // Disposable lookups intentionally remain stale until the one
        // explicit completion point.
        assert!(restored.get_item(&first).is_none());
        restored.finish_oplog_replay();

        assert_eq!(restored.get_item(&first).unwrap().text, "first");
        assert_eq!(restored.get_item(&second).unwrap().text, "second");
        assert!(restored.drain_events().is_empty());
        assert!(!restored.can_undo());
    }

    #[test]
    fn fresh_doc_cannot_undo_seed() {
        // Seed runs before the UndoManager is created, so it isn't on
        // the stack — the doc opens with nothing to undo.
        let doc = Doc::new().unwrap();
        assert!(!doc.can_undo());
        assert!(!doc.can_redo());
        assert!(!doc.undo().unwrap());
    }

    #[test]
    fn undo_after_same_peer_oplog_replay_spares_replayed_history() {
        // Stable peer ids mean boot replay carries the *same*
        // peer the live UndoManager is bound to. Loro only advances the
        // manager's internal counter on Local events, so without the
        // finish_oplog_replay re-arm the first local commit after boot
        // records one span stretching back to counter 0 — a single undo
        // would revert the entire replayed history (e.g. a whole JSON
        // import from the previous session).
        const PEER: u64 = 7;
        let source = Doc::new_with_peer(PEER).unwrap();
        let kept_a = source.add_item(LIST_INBOX, "imported a").unwrap();
        let kept_b = source.add_item(LIST_INBOX, "imported b").unwrap();
        let updates = source.export_updates_after_bytes(&[]).unwrap();

        let mut restored = Doc::empty_with_peer(PEER).unwrap();
        restored.replay_oplog_update(&updates).unwrap();
        restored.finish_oplog_replay();
        assert!(!restored.can_undo());

        let fresh = restored.add_item(LIST_INBOX, "post-boot").unwrap();
        assert!(restored.undo().unwrap());

        assert!(restored.get_item(&fresh).is_none());
        assert_eq!(restored.get_item(&kept_a).unwrap().text, "imported a");
        assert_eq!(restored.get_item(&kept_b).unwrap().text, "imported b");
        assert!(!restored.can_undo());
    }

    #[test]
    fn undo_after_same_peer_remote_blob_spares_imported_history() {
        // Same hazard through the encrypted-blob path (native boot_doc
        // replay, or a mid-session snapshot minted under a reused peer
        // slot): an import that advances the local peer's counter must
        // re-arm the UndoManager so the next local commit's undo span
        // starts after the imported ops.
        const PEER: u64 = 11;
        let dek = Dek::generate();
        let mut source = Doc::new_with_peer(PEER).unwrap();
        let kept = source.add_item(LIST_INBOX, "imported").unwrap();
        let blob = source.pending_export(&dek).unwrap().unwrap();

        let mut restored = Doc::empty_with_peer(PEER).unwrap();
        restored.apply_remote(&dek, &blob).unwrap();
        restored.drain_events();

        let fresh = restored.add_item(LIST_INBOX, "post-import").unwrap();
        assert!(restored.undo().unwrap());

        assert!(restored.get_item(&fresh).is_none());
        assert_eq!(restored.get_item(&kept).unwrap().text, "imported");
        assert!(!restored.can_undo());
    }

    #[test]
    fn undo_reverses_local_add_and_redo_replays_it() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "buy milk").unwrap();
        assert!(doc.can_undo());

        assert!(doc.undo().unwrap());
        assert!(doc.get_item(&id).is_none());
        assert!(doc.can_redo());

        assert!(doc.redo().unwrap());
        let view = doc.get_item(&id).unwrap();
        assert_eq!(view.text, "buy milk");
    }

    #[test]
    fn hard_delete_clears_undo_and_redo_history() {
        let doc = Doc::new().unwrap();
        let kept = doc.add_item(LIST_INBOX, "kept").unwrap();
        let gone = doc.add_item(LIST_INBOX, "gone").unwrap();
        doc.set_item_binned(&gone, true).unwrap();
        // Leave something on the redo stack too.
        let extra = doc.add_item(LIST_INBOX, "extra").unwrap();
        assert!(doc.undo().unwrap());
        assert!(doc.get_item(&extra).is_none());
        assert!(doc.can_undo());
        assert!(doc.can_redo());

        doc.delete_binned(&gone).unwrap();
        assert!(!doc.can_undo());
        assert!(!doc.can_redo());
        assert!(!doc.undo().unwrap());
        assert!(!doc.redo().unwrap());
        assert!(doc.get_item(&gone).is_none());
        assert!(doc.get_item(&kept).is_some());

        // Steps after the delete are undoable as usual.
        let after = doc.add_item(LIST_INBOX, "after").unwrap();
        assert!(doc.can_undo());
        assert!(doc.undo().unwrap());
        assert!(doc.get_item(&after).is_none());
        assert!(!doc.can_undo());
        assert!(doc.get_item(&gone).is_none());
    }

    #[test]
    fn empty_bin_clears_undo_history() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        doc.set_items_binned(&[a.as_str(), b.as_str()], true)
            .unwrap();
        assert!(doc.can_undo());
        assert_eq!(doc.empty_bin().unwrap(), 2);
        assert!(!doc.can_undo());
        assert!(!doc.undo().unwrap());
        assert!(doc.get_item(&a).is_none());
        assert!(doc.get_item(&b).is_none());
    }

    #[test]
    fn undo_emits_app_events() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "thing").unwrap();
        let _ = doc.drain_events();

        assert!(doc.undo().unwrap());
        let evs = doc.drain_events();
        assert_eq!(evs, vec![AppEvent::ItemRemoved { id: id.clone() }]);

        assert!(doc.redo().unwrap());
        let evs = doc.drain_events();
        assert_eq!(evs.len(), 1);
        assert!(matches!(
            &evs[0],
            AppEvent::ItemAdded { id: event_id, .. } if event_id == &id
        ));
    }

    #[test]
    fn undo_move_emits_only_the_moved_item() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let texts: Vec<String> = (0..200).map(|i| format!("item {i}")).collect();
        let refs: Vec<&str> = texts.iter().map(String::as_str).collect();
        let ids = doc.add_items_at(&l, &refs, 0).unwrap();
        let _ = doc.drain_events();

        let moved = ids[199].clone();
        doc.move_item(&moved, &l, 0).unwrap();
        let _ = doc.drain_events();
        assert!(doc.undo().unwrap());

        let evs = doc.drain_events();
        assert_eq!(evs.len(), 1, "undo should be surgical: {evs:?}");
        assert!(matches!(
            &evs[0],
            AppEvent::ItemMoved {
                id,
                open_index: Some(199),
            } if id == &moved
        ));
        assert_eq!(doc.open_item_ids(&l), ids);
    }

    #[test]
    fn undo_redo_round_trips_cross_list_move() {
        let doc = Doc::new().unwrap();
        let other = doc.add_list("Other").unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        let c = doc.add_item(LIST_INBOX, "c").unwrap();
        let o = doc.add_item(&other, "o").unwrap();
        let _ = doc.drain_events();

        // Cross-list move is one commit — one undo step.
        doc.move_item(&b, &other, 1).unwrap();
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![a.clone(), c.clone()]);
        assert_eq!(doc.open_item_ids(&other), vec![o.clone(), b.clone()]);

        assert!(doc.undo().unwrap());
        assert_eq!(
            doc.open_item_ids(LIST_INBOX),
            vec![a.clone(), b.clone(), c.clone()],
            "undo restores the item to its former position in the source list"
        );
        assert_eq!(doc.open_item_ids(&other), vec![o.clone()]);
        assert_eq!(doc.get_item(&b).unwrap().list_id, LIST_INBOX);
        assert_open_projection_matches_doc(&doc);

        assert!(doc.redo().unwrap());
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![a, c]);
        assert_eq!(doc.open_item_ids(&other), vec![o, b.clone()]);
        assert_eq!(doc.get_item(&b).unwrap().list_id, other);
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn plain_stepwise_undo_redo_round_trips_larger_reorder() {
        let doc = Doc::new().unwrap();
        let l = doc.add_list("L").unwrap();
        let texts: Vec<String> = (0..20).map(|i| format!("item {i}")).collect();
        let text_refs: Vec<&str> = texts.iter().map(|s| s.as_str()).collect();
        let ids = doc.add_items_at(&l, &text_refs, 0).unwrap();

        let moved_ids = vec![ids[5].clone(), ids[6].clone(), ids[7].clone()];
        let remaining: Vec<String> = ids
            .iter()
            .filter(|id| !moved_ids.contains(id))
            .cloned()
            .collect();
        let mut next_ids = remaining;
        next_ids.splice(10..10, moved_ids.clone());
        let mut current_ids = ids.clone();
        let mut steps = 0usize;

        for (index, id) in next_ids.iter().enumerate() {
            if current_ids[index] != *id {
                let current_index = current_ids
                    .iter()
                    .position(|cur| cur == id)
                    .expect("moved id must still exist");
                doc.move_item(id, &l, index).unwrap();
                current_ids.remove(current_index);
                current_ids.insert(index, id.clone());
                steps += 1;
            }
        }

        let after_move = doc.open_item_ids(&l);
        assert_eq!(after_move, next_ids);

        for _ in 0..steps {
            assert!(doc.undo().unwrap());
        }
        assert_eq!(doc.open_item_ids(&l), ids);

        for _ in 0..steps {
            assert!(doc.redo().unwrap());
        }
        assert_eq!(doc.open_item_ids(&l), after_move);
    }

    #[test]
    fn undo_skips_remote_ops() {
        // Remote ops imported via `apply_remote` carry origin "remote"
        // and must not be undoable from the local UndoManager. Local
        // mutations made on top of remote state remain undoable.
        let dek = Dek::generate();

        let mut a = Doc::new().unwrap();
        let remote_id = a.add_item(LIST_INBOX, "from A").unwrap();
        let remote_blob = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();

        let mut b = Doc::empty();
        b.apply_remote(&dek, &remote_blob).unwrap();
        // One remote import landed but b has made no local commits.
        assert!(!b.can_undo(), "remote-only ops must not be undoable");

        let local_id = b.add_item(LIST_INBOX, "local on top").unwrap();
        assert!(b.can_undo());

        assert!(b.undo().unwrap());
        assert!(
            b.get_item(&local_id).is_none(),
            "local add should be reversed"
        );
        assert!(
            b.get_item(&remote_id).is_some(),
            "remote item must survive the local undo"
        );
        assert!(
            !b.can_undo(),
            "remote ops still must not be undoable after local undo"
        );
    }

    // ---------- lifecycle (spec/data-model.md, spec/board.md) ----------

    #[test]
    fn new_item_defaults_to_backlog_with_created_at_fallback() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "x").unwrap();
        let it = doc.get_item(&id).unwrap();
        assert_eq!(it.lifecycle(), ItemLifecycle::Backlog);
        assert_eq!(it.state, WorkflowState::Backlog);
        assert_eq!(
            it.lifecycle_at, it.created_at,
            "absent register reads as [Backlog, created_at]"
        );
        assert!(it.is_open());
        assert!(it.started_at.is_none() && it.done_at.is_none());
        // The register itself stays unwritten for new items.
        let map = doc.find_item(&id).unwrap();
        assert!(map.get(KEY_LIFECYCLE).is_none());
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![id]);
    }

    #[test]
    fn add_item_in_state_captures_directly_into_open_lanes() {
        let doc = Doc::new().unwrap();
        for state in [
            WorkflowState::Todo,
            WorkflowState::InProgress,
            WorkflowState::Review,
        ] {
            let id = doc
                .add_item_in_state(LIST_INBOX, state.name(), state)
                .unwrap();
            let it = doc.get_item(&id).unwrap();
            assert_eq!(it.state, state);
            assert!(it.is_open());
            // Capturing straight into In Progress stamps started_at.
            assert_eq!(it.started_at.is_some(), state == WorkflowState::InProgress);
        }
        // Backlog capture leaves the register unwritten (same as add_item).
        let plain = doc
            .add_item_in_state(LIST_INBOX, "plain", WorkflowState::Backlog)
            .unwrap();
        let map = doc.find_item(&plain).unwrap();
        assert!(map.get(KEY_LIFECYCLE).is_none());
        // Done is not a capture lane.
        assert!(matches!(
            doc.add_item_in_state(LIST_INBOX, "nope", WorkflowState::Done)
                .unwrap_err(),
            DocError::Invalid(_)
        ));
    }

    #[test]
    fn open_state_flips_preserve_list_order() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        let c = doc.add_item(LIST_INBOX, "c").unwrap();
        let ordered = vec![a.clone(), b.clone(), c.clone()];
        assert_eq!(doc.open_item_ids(LIST_INBOX), ordered);
        // Walk b around the open ladder: the shared Open order never moves.
        for lc in [
            ItemLifecycle::Todo,
            ItemLifecycle::InProgress,
            ItemLifecycle::Review,
            ItemLifecycle::Backlog,
        ] {
            doc.set_item_lifecycle(&b, lc).unwrap();
            assert_eq!(doc.open_item_ids(LIST_INBOX), ordered);
            assert_eq!(doc.get_item(&b).unwrap().lifecycle(), lc);
        }
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn undone_returns_to_the_lane_it_was_closed_from() {
        // Closing records the open lane left in the register; un-done
        // writes that lane back, not Backlog.
        let doc = Doc::new().unwrap();
        let id = doc
            .add_item_in_state(LIST_INBOX, "x", WorkflowState::Review)
            .unwrap();
        doc.set_item_lifecycle(&id, ItemLifecycle::Done).unwrap();
        let done = doc.get_item(&id).unwrap();
        assert_eq!(done.lifecycle(), ItemLifecycle::Done);
        assert_eq!(done.from_state, Some(WorkflowState::Review));
        doc.set_item_done(&id, false).unwrap();
        let reopened = doc.get_item(&id).unwrap();
        assert_eq!(reopened.lifecycle(), ItemLifecycle::Review);
        assert_eq!(reopened.from_state, None, "an open item carries none");
        assert_open_projection_matches_doc(&doc);

        // Done to Cancelled and back keeps the lane; a bin and restore in
        // between leaves the register alone.
        doc.set_item_lifecycle(&id, ItemLifecycle::Done).unwrap();
        doc.set_item_lifecycle(&id, ItemLifecycle::Cancelled)
            .unwrap();
        doc.set_item_binned(&id, true).unwrap();
        doc.set_item_binned(&id, false).unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().from_state,
            Some(WorkflowState::Review)
        );
        doc.set_item_done(&id, false).unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().lifecycle(),
            ItemLifecycle::Review
        );

        // Closed from Backlog: nothing recorded, the register stays
        // `[state, at]`, and un-done lands in Backlog.
        let plain = doc.add_item(LIST_INBOX, "plain").unwrap();
        doc.set_item_done(&plain, true).unwrap();
        assert_eq!(doc.get_item(&plain).unwrap().from_state, None);
        let map = doc.find_item(&plain).unwrap();
        let stored = map.get(KEY_LIFECYCLE).unwrap().into_value().unwrap();
        assert_eq!(stored.into_list().unwrap().len(), 2);
        doc.set_item_done(&plain, false).unwrap();
        assert_eq!(
            doc.get_item(&plain).unwrap().lifecycle(),
            ItemLifecycle::Backlog
        );

        // An explicit open target wins over the recorded lane.
        doc.set_item_lifecycle(&id, ItemLifecycle::Done).unwrap();
        doc.set_item_lifecycle(&id, ItemLifecycle::Todo).unwrap();
        let v = doc.get_item(&id).unwrap();
        assert_eq!(v.lifecycle(), ItemLifecycle::Todo);
        assert_eq!(v.from_state, None);
    }

    #[test]
    fn from_state_reads_leniently_and_round_trips() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "x").unwrap();
        let map = doc.find_item(&id).unwrap();
        let write = |members: Vec<LoroValue>| {
            map.insert(KEY_LIFECYCLE, LoroValue::List(members.into()))
                .unwrap();
            doc.inner.commit();
        };
        let done = LoroValue::I64(WorkflowState::Done.code());
        // A lane this build doesn't know, a closed one, and a non-integer
        // all read as absent, with the item still Done.
        for from in [
            LoroValue::I64(99),
            LoroValue::I64(WorkflowState::Cancelled.code()),
            LoroValue::String("review".into()),
        ] {
            write(vec![done.clone(), LoroValue::I64(7), from]);
            assert_eq!(read_workflow(&map), Some((WorkflowState::Done, 7, None)));
        }
        // An open item never reports one, whatever is stored.
        write(vec![
            LoroValue::I64(WorkflowState::Todo.code()),
            LoroValue::I64(7),
            LoroValue::I64(WorkflowState::Review.code()),
        ]);
        assert_eq!(read_workflow(&map), Some((WorkflowState::Todo, 7, None)));

        // Export and import carry it, and with it the fingerprint.
        let src = Doc::new().unwrap();
        let id = src
            .add_item_in_state(LIST_INBOX, "x", WorkflowState::InProgress)
            .unwrap();
        src.set_item_done(&id, true).unwrap();
        let export = src.export_json();
        assert_eq!(
            export.items[0].lifecycle.from_state.as_deref(),
            Some("in_progress")
        );
        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();
        assert_eq!(
            dst.get_item(&id).unwrap().from_state,
            Some(WorkflowState::InProgress)
        );
        dst.set_item_done(&id, false).unwrap();
        assert_eq!(
            dst.get_item(&id).unwrap().lifecycle(),
            ItemLifecycle::InProgress
        );
    }

    #[test]
    fn undone_on_an_open_item_is_a_no_op() {
        let doc = Doc::new().unwrap();
        // Un-done on a non-Done item is a no-op, not a Backlog write.
        let open = doc
            .add_item_in_state(LIST_INBOX, "y", WorkflowState::InProgress)
            .unwrap();
        let _ = doc.drain_events();
        doc.set_item_done(&open, false).unwrap();
        assert!(doc.drain_events().is_empty());
        assert_eq!(
            doc.get_item(&open).unwrap().lifecycle(),
            ItemLifecycle::InProgress
        );
    }

    #[test]
    fn binning_and_restoring_preserves_workflow_register() {
        let doc = Doc::new().unwrap();
        let backlog = doc.add_item(LIST_INBOX, "backlog").unwrap();
        let progress = doc
            .add_item_in_state(LIST_INBOX, "progress", WorkflowState::InProgress)
            .unwrap();
        let done = doc.add_item(LIST_INBOX, "done").unwrap();
        doc.set_item_lifecycle(&done, ItemLifecycle::Done).unwrap();
        let done_at_before = doc.get_item(&done).unwrap().lifecycle_at;

        for id in [&backlog, &progress, &done] {
            doc.set_item_lifecycle(id, ItemLifecycle::Binned).unwrap();
            assert_eq!(doc.get_item(id).unwrap().lifecycle(), ItemLifecycle::Binned);
        }
        // Restore (clear the mask only) reveals each preserved state —
        // including Done, with its register timestamp untouched.
        doc.set_item_binned(&backlog, false).unwrap();
        doc.set_item_binned(&progress, false).unwrap();
        doc.set_item_binned(&done, false).unwrap();
        assert_eq!(
            doc.get_item(&backlog).unwrap().lifecycle(),
            ItemLifecycle::Backlog
        );
        assert_eq!(
            doc.get_item(&progress).unwrap().lifecycle(),
            ItemLifecycle::InProgress
        );
        let restored = doc.get_item(&done).unwrap();
        assert_eq!(restored.lifecycle(), ItemLifecycle::Done);
        assert_eq!(
            restored.lifecycle_at, done_at_before,
            "restore never touches the register"
        );
    }

    #[test]
    fn reapplying_resolved_state_is_a_noop() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "x").unwrap();
        let _ = doc.drain_events();
        // Backlog onto a fresh (register-less) item: no commit, no event.
        let vv = doc.oplog_vv();
        doc.set_item_lifecycle(&id, ItemLifecycle::Backlog).unwrap();
        assert!(doc.drain_events().is_empty());
        assert_eq!(doc.oplog_vv(), vv);
        // Same-state re-apply after a real transition keeps the timestamp.
        doc.set_item_lifecycle(&id, ItemLifecycle::Todo).unwrap();
        let at = doc.get_item(&id).unwrap().lifecycle_at;
        let _ = doc.drain_events();
        doc.set_item_lifecycle(&id, ItemLifecycle::Todo).unwrap();
        assert!(doc.drain_events().is_empty());
        assert_eq!(doc.get_item(&id).unwrap().lifecycle_at, at);
        // Re-binning an already-binned item is a no-op too.
        doc.set_item_lifecycle(&id, ItemLifecycle::Binned).unwrap();
        let binned_at = doc.get_item(&id).unwrap().binned_at;
        let _ = doc.drain_events();
        doc.set_item_lifecycle(&id, ItemLifecycle::Binned).unwrap();
        assert!(doc.drain_events().is_empty());
        assert_eq!(doc.get_item(&id).unwrap().binned_at, binned_at);
    }

    #[test]
    fn reflection_stamps_ride_transitions() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "x").unwrap();
        // First entry into In Progress stamps started_at, write-once.
        doc.set_item_lifecycle(&id, ItemLifecycle::InProgress)
            .unwrap();
        let started = doc.get_item(&id).unwrap().started_at.unwrap();
        std::thread::sleep(std::time::Duration::from_millis(2));
        doc.set_item_lifecycle(&id, ItemLifecycle::Review).unwrap();
        doc.set_item_lifecycle(&id, ItemLifecycle::InProgress)
            .unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().started_at,
            Some(started),
            "started_at is write-once"
        );
        // Each entry into Done stamps done_at; un-done never clears it.
        doc.set_item_lifecycle(&id, ItemLifecycle::Done).unwrap();
        let first_done = doc.get_item(&id).unwrap().done_at.unwrap();
        doc.set_item_done(&id, false).unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().done_at,
            Some(first_done),
            "done_at survives un-done"
        );
        std::thread::sleep(std::time::Duration::from_millis(2));
        doc.set_item_lifecycle(&id, ItemLifecycle::Done).unwrap();
        let second_done = doc.get_item(&id).unwrap().done_at.unwrap();
        assert!(second_done > first_done, "done_at re-stamps on each entry");
    }

    #[test]
    fn done_view_sorts_by_register_at_desc() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        doc.set_item_lifecycle(&a, ItemLifecycle::Done).unwrap();
        std::thread::sleep(std::time::Duration::from_millis(2));
        doc.set_item_lifecycle(&b, ItemLifecycle::Done).unwrap();
        assert_eq!(doc.done_item_ids(), vec![b.clone(), a.clone()]);
        // Re-completing a re-stamps the register; it moves to the top.
        doc.set_item_done(&a, false).unwrap();
        std::thread::sleep(std::time::Duration::from_millis(2));
        doc.set_item_lifecycle(&a, ItemLifecycle::Done).unwrap();
        assert_eq!(doc.done_item_ids(), vec![a, b]);
    }

    #[test]
    fn open_projection_contains_all_four_open_states() {
        let doc = Doc::new().unwrap();
        let backlog = doc.add_item(LIST_INBOX, "backlog").unwrap();
        let todo = doc
            .add_item_in_state(LIST_INBOX, "todo", WorkflowState::Todo)
            .unwrap();
        let progress = doc
            .add_item_in_state(LIST_INBOX, "progress", WorkflowState::InProgress)
            .unwrap();
        let review = doc
            .add_item_in_state(LIST_INBOX, "review", WorkflowState::Review)
            .unwrap();
        let done = doc.add_item(LIST_INBOX, "done").unwrap();
        let binned = doc.add_item(LIST_INBOX, "binned").unwrap();
        doc.set_item_lifecycle(&done, ItemLifecycle::Done).unwrap();
        doc.set_item_lifecycle(&binned, ItemLifecycle::Binned)
            .unwrap();
        assert_eq!(
            doc.open_item_ids(LIST_INBOX),
            vec![backlog, todo, progress, review]
        );
        assert_eq!(doc.done_item_ids(), vec![done]);
        assert_eq!(doc.binned_item_ids(), vec![binned]);
    }

    #[test]
    fn cancelled_is_closed_not_done() {
        // Cancelled is a terminal sibling of Done: it leaves the open
        // projection and joins the Done view, but is not a completion —
        // `done_at` is never stamped and `is_done()` stays false.
        let doc = Doc::new().unwrap();
        let id = doc
            .add_item_in_state(LIST_INBOX, "x", WorkflowState::InProgress)
            .unwrap();
        doc.set_item_lifecycle(&id, ItemLifecycle::Cancelled)
            .unwrap();
        let v = doc.get_item(&id).unwrap();
        assert_eq!(v.lifecycle(), ItemLifecycle::Cancelled);
        assert!(v.is_cancelled());
        assert!(v.is_closed());
        assert!(!v.is_done());
        assert!(!v.is_open());
        assert_eq!(v.done_at, None, "cancelling is not a completion");
        assert!(v.started_at.is_some(), "reflection stamps are untouched");
        assert!(doc.open_item_ids(LIST_INBOX).is_empty());
        assert_eq!(doc.done_item_ids(), vec![id.clone()]);
        // Un-done applies to Cancelled too, back to the lane it left.
        doc.set_item_done(&id, false).unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().lifecycle(),
            ItemLifecycle::InProgress
        );
        // Direct capture into Cancelled is rejected like Done.
        assert!(
            doc.add_item_in_state(LIST_INBOX, "y", WorkflowState::Cancelled)
                .is_err()
        );
    }

    #[test]
    fn cancelling_prunes_focus_like_done() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "x").unwrap();
        doc.add_to_focus(&id, usize::MAX).unwrap();
        assert_eq!(doc.focus_refs(), vec![id.clone()]);
        let _ = doc.drain_events();
        doc.set_item_lifecycle(&id, ItemLifecycle::Cancelled)
            .unwrap();
        assert!(doc.focus_refs().is_empty());
        assert_eq!(
            doc.focus_list().len(),
            0,
            "ref physically removed on Cancel"
        );
        assert!(doc.drain_events().contains(&AppEvent::FocusChanged));
        // Restoring it to an open state does not re-focus.
        doc.set_item_done(&id, false).unwrap();
        assert!(doc.focus_refs().is_empty());
        assert_eq!(doc.focus_list().len(), 0);
    }

    #[test]
    fn cancelled_survives_bin_and_restore() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "x").unwrap();
        doc.set_item_lifecycle(&id, ItemLifecycle::Cancelled)
            .unwrap();
        doc.set_item_lifecycle(&id, ItemLifecycle::Binned).unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().lifecycle(),
            ItemLifecycle::Binned
        );
        assert!(doc.done_item_ids().is_empty(), "bin owns binned items");
        doc.set_item_binned(&id, false).unwrap();
        assert_eq!(
            doc.get_item(&id).unwrap().lifecycle(),
            ItemLifecycle::Cancelled
        );
        assert_eq!(doc.done_item_ids(), vec![id]);
    }

    #[test]
    fn unparseable_register_degrades_to_backlog() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "x").unwrap();
        let map = doc.find_item(&id).unwrap();
        // A future client's state code, and outright garbage — both read
        // as the [Backlog, created_at] fallback: visible and open.
        for garbage in [
            LoroValue::List(vec![LoroValue::I64(99), LoroValue::I64(1)].into()),
            LoroValue::String("nonsense".to_string().into()),
            LoroValue::List(vec![LoroValue::I64(1)].into()),
        ] {
            map.insert(KEY_LIFECYCLE, garbage).unwrap();
            doc.inner.commit();
            doc.rebuild_index();
            let it = doc.get_item(&id).unwrap();
            assert_eq!(it.state, WorkflowState::Backlog);
            assert_eq!(it.lifecycle_at, it.created_at);
            assert!(it.is_open(), "future state must never hide data");
            assert_eq!(doc.open_item_ids(LIST_INBOX), vec![id.clone()]);
        }
    }

    #[test]
    fn events_carry_state_and_open_index() {
        let doc = Doc::new().unwrap();
        let _ = doc.drain_events();
        let a = doc.add_item(LIST_INBOX, "a").unwrap(); // Backlog
        let b = doc
            .add_item_in_state(LIST_INBOX, "b", WorkflowState::InProgress)
            .unwrap();
        match doc.drain_events().as_slice() {
            [
                AppEvent::ItemAdded {
                    id: ia,
                    state: sa,
                    open_index: oa,
                    ..
                },
                AppEvent::ItemAdded {
                    id: ib,
                    state: sb,
                    started_at: stb,
                    open_index: ob,
                    ..
                },
            ] => {
                assert_eq!((ia, *sa, *oa), (&a, WorkflowState::Backlog, Some(0)));
                assert_eq!((ib, *sb, *ob), (&b, WorkflowState::InProgress, Some(1)));
                assert!(stb.is_some(), "In Progress capture stamps started_at");
            }
            other => panic!("unexpected add events: {other:?}"),
        }
        // Open→open flip keeps the item at its open index; the event
        // carries the new register state.
        doc.set_item_lifecycle(&a, ItemLifecycle::Todo).unwrap();
        let evs = doc.drain_events();
        assert!(
            matches!(
                evs.as_slice(),
                [AppEvent::ItemLifecycleChanged {
                    id,
                    state: WorkflowState::Todo,
                    done_at: None,
                    binned_at: None,
                    open_index: Some(0),
                    ..
                }] if id == &a
            ),
            "got {evs:?}"
        );
    }

    #[test]
    fn export_import_round_trips_v3_lifecycle() {
        let src = Doc::new().unwrap();
        let _backlog = src.add_item(LIST_INBOX, "backlog").unwrap();
        let _review = src
            .add_item_in_state(LIST_INBOX, "review", WorkflowState::Review)
            .unwrap();
        let started = src
            .add_item_in_state(LIST_INBOX, "started", WorkflowState::InProgress)
            .unwrap();
        let done = src.add_item(LIST_INBOX, "done").unwrap();
        src.set_item_lifecycle(&done, ItemLifecycle::Done).unwrap();
        let cancelled = src.add_item(LIST_INBOX, "cancelled").unwrap();
        src.set_item_lifecycle(&cancelled, ItemLifecycle::Cancelled)
            .unwrap();

        let export = src.export_json();
        let by_text = |t: &str| export.items.iter().find(|i| i.text == t).unwrap();
        // Every v3 item carries the register with a named state.
        assert_eq!(by_text("backlog").lifecycle.state, "backlog");
        assert_eq!(by_text("review").lifecycle.state, "review");
        assert_eq!(by_text("started").lifecycle.state, "in_progress");
        assert_eq!(by_text("done").lifecycle.state, "done");
        assert_eq!(by_text("cancelled").lifecycle.state, "cancelled");
        assert!(by_text("started").started_at.is_some());
        assert!(by_text("done").done_at.is_some());
        assert!(by_text("cancelled").done_at.is_none());

        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();
        let view_of = |t: &str| dst.all_items().into_iter().find(|i| i.text == t).unwrap();
        assert_eq!(view_of("backlog").lifecycle(), ItemLifecycle::Backlog);
        assert_eq!(view_of("review").lifecycle(), ItemLifecycle::Review);
        assert_eq!(view_of("started").lifecycle(), ItemLifecycle::InProgress);
        assert_eq!(view_of("done").lifecycle(), ItemLifecycle::Done);
        assert_eq!(view_of("cancelled").lifecycle(), ItemLifecycle::Cancelled);
        assert_eq!(
            view_of("started").started_at,
            src.get_item(&started).unwrap().started_at,
            "reflection stamps round-trip"
        );
        assert_eq!(
            view_of("done").lifecycle_at,
            src.get_item(&done).unwrap().lifecycle_at,
            "register timestamps round-trip"
        );
    }

    #[test]
    fn import_degrades_unknown_register_state_to_backlog() {
        let src = Doc::new().unwrap();
        let _ = src.add_item(LIST_INBOX, "future").unwrap();
        let mut export = src.export_json();
        export.items[0].lifecycle = ExportLifecycle {
            state: "hologram".to_string(),
            at: 42,
            from_state: None,
        };
        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();
        let it = dst.all_items().into_iter().next().unwrap();
        assert_eq!(it.state, WorkflowState::Backlog);
        assert!(it.is_open());
    }

    #[test]
    fn fingerprint_covers_workflow_state() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "x").unwrap();
        let before = doc.fingerprint();
        doc.set_item_lifecycle(&id, ItemLifecycle::Todo).unwrap();
        let todo = doc.fingerprint();
        assert_ne!(todo, before, "register state must diverge the hash");
        // Returning to Backlog writes a *new* [Backlog, now] register —
        // the transition time is logical state, so the hash stays new.
        doc.set_item_lifecycle(&id, ItemLifecycle::Backlog).unwrap();
        assert_ne!(doc.fingerprint(), todo);
    }

    #[test]
    fn concurrent_lifecycle_writes_converge() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let item = a.add_item(LIST_INBOX, "shared").unwrap();
        let mut b = Doc::empty();
        let blob = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.apply_remote(&dek, &blob).unwrap();

        // Concurrent divergent transitions: A marks Done, B marks Review.
        a.set_item_lifecycle(&item, ItemLifecycle::Done).unwrap();
        b.set_item_lifecycle(&item, ItemLifecycle::Review).unwrap();
        let blob_a = a.pending_export(&dek).unwrap().unwrap();
        let blob_b = b.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.mark_persisted();
        a.apply_remote(&dek, &blob_b).unwrap();
        b.apply_remote(&dek, &blob_a).unwrap();

        assert_eq!(a.fingerprint(), b.fingerprint(), "replicas must converge");
        // The whole-value register merged by LWW: both replicas resolve
        // the identical state and timestamp.
        let (va, vb) = (a.get_item(&item).unwrap(), b.get_item(&item).unwrap());
        assert_eq!(va.lifecycle(), vb.lifecycle());
        assert_eq!(va.lifecycle_at, vb.lifecycle_at);
        assert_open_projection_matches_doc(&a);
        assert_open_projection_matches_doc(&b);
    }

    #[test]
    fn concurrent_bin_and_transition_converge_to_both() {
        // A bins while B (offline) moves the item to Review: the merge is
        // binned with Review preserved underneath for restore.
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let item = a.add_item(LIST_INBOX, "shared").unwrap();
        let seed = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let mut b = Doc::empty();
        b.apply_remote(&dek, &seed).unwrap();

        a.set_item_lifecycle(&item, ItemLifecycle::Binned).unwrap();
        b.set_item_lifecycle(&item, ItemLifecycle::Review).unwrap();
        let blob_a = a.pending_export(&dek).unwrap().unwrap();
        let blob_b = b.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.mark_persisted();
        a.apply_remote(&dek, &blob_b).unwrap();
        b.apply_remote(&dek, &blob_a).unwrap();

        assert_eq!(a.fingerprint(), b.fingerprint());
        let v = a.get_item(&item).unwrap();
        assert_eq!(v.lifecycle(), ItemLifecycle::Binned);
        assert_eq!(v.state, WorkflowState::Review);
        // Restore reveals the other device's transition.
        a.set_item_binned(&item, false).unwrap();
        assert_eq!(
            a.get_item(&item).unwrap().lifecycle(),
            ItemLifecycle::Review
        );
    }

    // ---------- focus (spec/focus.md) ----------

    #[test]
    fn focus_ref_encode_parse_roundtrips_both_forms() {
        let local = FocusRef::local("abc");
        assert_eq!(local.encode(), "abc");
        assert_eq!(FocusRef::parse("abc"), Some(FocusRef::local("abc")));
        assert!(FocusRef::parse("abc").unwrap().is_local());

        let cross = FocusRef {
            doc_id: Some("doc1".into()),
            item_id: "item2".into(),
        };
        assert_eq!(cross.encode(), "doc1:item2");
        assert_eq!(FocusRef::parse("doc1:item2"), Some(cross));
        assert!(!FocusRef::parse("doc1:item2").unwrap().is_local());

        // Malformed: empty, empty component either side.
        assert_eq!(FocusRef::parse(""), None);
        assert_eq!(FocusRef::parse(":x"), None);
        assert_eq!(FocusRef::parse("x:"), None);
    }

    #[test]
    fn focus_add_reorder_remove() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        let c = doc.add_item(LIST_INBOX, "c").unwrap();

        doc.add_to_focus(&a, usize::MAX).unwrap();
        doc.add_to_focus(&b, usize::MAX).unwrap();
        doc.add_to_focus(&c, 0).unwrap(); // insert at top
        assert_eq!(doc.focus_refs(), vec![c.clone(), a.clone(), b.clone()]);
        assert_eq!(
            doc.focus_view()
                .iter()
                .map(|v| v.id.clone())
                .collect::<Vec<_>>(),
            vec![c.clone(), a.clone(), b.clone()]
        );

        doc.move_in_focus(&c, 2).unwrap(); // c to the bottom
        assert_eq!(doc.focus_refs(), vec![a.clone(), b.clone(), c.clone()]);

        doc.remove_from_focus(&b).unwrap();
        assert_eq!(doc.focus_refs(), vec![a, c]);
    }

    #[test]
    fn focus_foreign_refs_survive_sweeps_and_surface_as_entries() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        doc.add_to_focus(&a, usize::MAX).unwrap();
        doc.add_foreign_to_focus("doc2", "f1", usize::MAX).unwrap();
        doc.add_to_focus(&b, usize::MAX).unwrap();

        // Local view skips the foreign entry; the full lens keeps order.
        assert_eq!(doc.focus_refs(), vec![a.clone(), b.clone()]);
        assert_eq!(
            doc.focus_entries(),
            vec![
                FocusRef::local(&a),
                FocusRef::foreign("doc2", "f1"),
                FocusRef::local(&b)
            ]
        );

        // Every sweep path keeps it: a focus mutation, a close, reconcile.
        doc.move_in_focus(&b, 0).unwrap();
        doc.set_items_done(&[a.as_str()], true).unwrap();
        doc.reconcile().unwrap();
        assert_eq!(
            doc.focus_entries(),
            vec![FocusRef::local(&b), FocusRef::foreign("doc2", "f1")]
        );
        // Raw container matches the entries exactly after the sweeps.
        assert_eq!(doc.focus_raw(), vec![b.clone(), "doc2:f1".to_string()]);
    }

    #[test]
    fn focus_entry_indices_span_foreign_entries() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        doc.add_foreign_to_focus("doc2", "f1", 0).unwrap();
        doc.add_foreign_to_focus("doc2", "f2", usize::MAX).unwrap();
        // Index 1 lands between the two foreign entries.
        doc.add_to_focus(&a, 1).unwrap();
        assert_eq!(
            doc.focus_entries(),
            vec![
                FocusRef::foreign("doc2", "f1"),
                FocusRef::local(&a),
                FocusRef::foreign("doc2", "f2")
            ]
        );
        // Moving a foreign entry by its item id addresses entry positions.
        doc.move_in_focus("f2", 0).unwrap();
        assert_eq!(
            doc.focus_entries()
                .iter()
                .map(|r| r.item_id.clone())
                .collect::<Vec<_>>(),
            vec!["f2".to_string(), "f1".to_string(), a.clone()]
        );
        // Batch add prepends above everything, foreign included.
        doc.add_to_focus_many(&[b.as_str()]).unwrap();
        assert_eq!(doc.focus_entries()[0], FocusRef::local(&b));
    }

    #[test]
    fn focus_foreign_removed_by_item_id_in_either_form() {
        let doc = Doc::new().unwrap();
        doc.add_foreign_to_focus("doc2", "f1", usize::MAX).unwrap();
        doc.add_foreign_to_focus("doc2", "f2", usize::MAX).unwrap();
        doc.add_foreign_to_focus("doc3", "f3", usize::MAX).unwrap();
        doc.remove_from_focus("f1").unwrap();
        doc.remove_from_focus_many(&["f3", "missing"]).unwrap();
        assert_eq!(doc.focus_entries(), vec![FocusRef::foreign("doc2", "f2")]);
        // A ref to a doc that is no longer open is pruned the same way.
        doc.remove_from_focus("f2").unwrap();
        assert!(doc.focus_entries().is_empty());
    }

    #[test]
    fn focus_dedups_by_item_id_across_forms_and_rejects_bad_ids() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        doc.add_to_focus(&a, usize::MAX).unwrap();
        // Same item id in foreign form: no-op, nothing committed.
        let before = doc.focus_raw();
        doc.add_foreign_to_focus("doc2", &a, 0).unwrap();
        assert_eq!(doc.focus_raw(), before);
        // And the reverse: foreign first, local add is a no-op.
        doc.add_foreign_to_focus("doc2", "f1", usize::MAX).unwrap();
        doc.add_foreign_to_focus("doc9", "f1", 0).unwrap();
        assert_eq!(
            doc.focus_entries(),
            vec![FocusRef::local(&a), FocusRef::foreign("doc2", "f1")]
        );
        // A raw duplicate (concurrent adds merged) sweeps to one, first wins.
        doc.focus_list().push("doc9:f1").unwrap();
        doc.inner.commit();
        doc.move_in_focus(&a, 0).unwrap();
        assert_eq!(doc.focus_raw(), vec![a.clone(), "doc2:f1".to_string()]);

        assert!(matches!(
            doc.add_foreign_to_focus("", "f1", 0),
            Err(DocError::Invalid(_))
        ));
        assert!(matches!(
            doc.add_foreign_to_focus("a:b", "f1", 0),
            Err(DocError::Invalid(_))
        ));
        assert!(matches!(
            doc.add_foreign_to_focus("doc2", "", 0),
            Err(DocError::Invalid(_))
        ));
        // Malformed slots are still garbage.
        doc.focus_list().push(":x").unwrap();
        doc.inner.commit();
        assert_eq!(doc.focus_entries().len(), 2);
        doc.reconcile().unwrap();
        assert_eq!(doc.focus_raw().len(), 2);
    }

    #[test]
    fn focus_add_already_focused_is_noop() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        doc.add_to_focus(&a, usize::MAX).unwrap();
        doc.add_to_focus(&b, usize::MAX).unwrap();
        // Re-adding `a` must not move it to top and must not duplicate.
        doc.add_to_focus(&a, 0).unwrap();
        assert_eq!(doc.focus_refs(), vec![a, b]);
        assert_eq!(doc.focus_list().len(), 2);
    }

    #[test]
    fn focus_add_many_prepends_in_order_and_skips_ineligible() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        let c = doc.add_item(LIST_INBOX, "c").unwrap();
        let d = doc.add_item(LIST_INBOX, "d").unwrap();
        // `a` is already focused; `c` is done (ineligible); `d` repeats.
        doc.add_to_focus(&a, usize::MAX).unwrap();
        doc.set_item_done(&c, true).unwrap();

        doc.add_to_focus_many(&[&a, &b, &c, &d, &d, "deadbeef"])
            .unwrap();
        // b + d prepended to the top in order, landing above the already-
        // present a; c skipped (done), the duplicate d and unknown id
        // skipped.
        assert_eq!(doc.focus_refs(), vec![b, d, a]);
    }

    #[test]
    fn focus_remove_many_removes_all_targets_in_one_commit() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        let c = doc.add_item(LIST_INBOX, "c").unwrap();
        doc.add_to_focus(&a, usize::MAX).unwrap();
        doc.add_to_focus(&b, usize::MAX).unwrap();
        doc.add_to_focus(&c, usize::MAX).unwrap();

        doc.remove_from_focus_many(&[&a, &c, "deadbeef"]).unwrap();
        assert_eq!(doc.focus_refs(), vec![b]);
    }

    #[test]
    fn focus_add_unknown_item_errors() {
        let doc = Doc::new().unwrap();
        assert!(matches!(
            doc.add_to_focus("deadbeef", 0).unwrap_err(),
            DocError::ItemNotFound(_)
        ));
    }

    #[test]
    fn focus_add_done_item_is_noop() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        doc.set_item_done(&a, true).unwrap();
        doc.add_to_focus(&a, usize::MAX).unwrap();
        assert!(doc.focus_refs().is_empty());
        assert_eq!(doc.focus_list().len(), 0);
    }

    #[test]
    fn focus_dedup_first_wins_and_reconcile_prunes() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        doc.add_to_focus(&a, usize::MAX).unwrap();
        // Inject a raw duplicate directly (a concurrent double-add shape).
        doc.focus_list()
            .push(FocusRef::local(&a).encode().as_str())
            .unwrap();
        doc.inner.commit();
        assert_eq!(doc.focus_list().len(), 2);
        // Projection dedups (first wins), read never mutates.
        assert_eq!(doc.focus_refs(), vec![a.clone()]);
        assert_eq!(doc.focus_list().len(), 2);
        // Reconcile prunes the duplicate.
        assert_eq!(doc.reconcile().unwrap(), 1);
        assert_eq!(doc.focus_list().len(), 1);
        assert_eq!(doc.focus_refs(), vec![a]);
        assert_eq!(doc.reconcile().unwrap(), 0);
    }

    #[test]
    fn focus_done_auto_removes_ref_and_undone_does_not_reappear() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        doc.add_to_focus(&a, usize::MAX).unwrap();
        assert_eq!(doc.focus_list().len(), 1);
        let _ = doc.drain_events();

        // Done evaporates the item from Focus AND removes the underlying ref.
        doc.set_item_done(&a, true).unwrap();
        assert!(doc.focus_refs().is_empty());
        assert_eq!(doc.focus_list().len(), 0, "ref physically removed on Done");
        assert!(
            doc.drain_events().contains(&AppEvent::FocusChanged),
            "Done that clears a focus ref emits FocusChanged"
        );

        // Un-done does NOT bring it back — re-add is deliberate.
        doc.set_item_done(&a, false).unwrap();
        assert!(doc.focus_refs().is_empty());
        assert_eq!(doc.focus_list().len(), 0);
    }

    #[test]
    fn focus_done_removes_ref_via_lifecycle_and_bulk_paths() {
        // The board uses set_item_lifecycle; other callers use set_items_done.
        // Both must self-compact Focus, like set_item_done.
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        doc.add_to_focus(&a, usize::MAX).unwrap();
        doc.add_to_focus(&b, usize::MAX).unwrap();

        doc.set_item_lifecycle(&a, ItemLifecycle::Done).unwrap();
        assert_eq!(doc.focus_refs(), vec![b.clone()]);
        assert_eq!(doc.focus_list().len(), 1);

        doc.set_items_done(&[b.as_str()], true).unwrap();
        assert!(doc.focus_refs().is_empty());
        assert_eq!(doc.focus_list().len(), 0);
    }

    #[test]
    fn focus_binned_is_filtered_then_swept_on_next_interaction() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        doc.add_to_focus(&a, usize::MAX).unwrap();

        // Binning does NOT touch the focus container (unlike Done).
        doc.set_item_binned(&a, true).unwrap();
        assert!(doc.focus_refs().is_empty(), "binned filtered from view");
        assert_eq!(doc.focus_list().len(), 1, "ref left in place, not swept");

        // The next focus interaction folds in the sweep.
        doc.add_to_focus(&b, usize::MAX).unwrap();
        assert_eq!(doc.focus_refs(), vec![b]);
        assert_eq!(doc.focus_list().len(), 1, "dead binned ref swept");
    }

    #[test]
    fn focus_hard_delete_leaves_dead_ref_gcd_by_reconcile() {
        let doc = Doc::new().unwrap();
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        doc.add_to_focus(&a, usize::MAX).unwrap();
        doc.set_item_binned(&a, true).unwrap();
        doc.delete_binned(&a).unwrap(); // hard delete
        assert!(doc.focus_refs().is_empty(), "missing item filtered out");
        assert_eq!(doc.focus_list().len(), 1, "dead ref survives as garbage");
        assert_eq!(doc.reconcile().unwrap(), 1);
        assert_eq!(doc.focus_list().len(), 0);
    }

    #[test]
    fn focus_local_add_and_remote_apply_emit_focus_changed() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let x = a.add_item(LIST_INBOX, "x").unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);

        a.add_to_focus(&x, usize::MAX).unwrap();
        assert!(
            a.drain_events().contains(&AppEvent::FocusChanged),
            "local focus add emits FocusChanged"
        );
        let blob = a.pending_export(&dek).unwrap().unwrap();
        b.apply_remote(&dek, &blob).unwrap();
        let evs = b.drain_events();
        assert!(
            evs.contains(&AppEvent::FocusChanged),
            "remote focus op emits FocusChanged, got {evs:?}"
        );
        assert!(
            !evs.contains(&AppEvent::FullResync),
            "focus-only frame should translate surgically, got {evs:?}"
        );
        assert_eq!(b.focus_refs(), vec![x]);
    }

    #[test]
    fn focus_concurrent_add_converges() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let x = a.add_item(LIST_INBOX, "x").unwrap();
        let y = a.add_item(LIST_INBOX, "y").unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);

        // Concurrent, divergent focus adds.
        a.add_to_focus(&x, usize::MAX).unwrap();
        b.add_to_focus(&y, usize::MAX).unwrap();
        let blob_a = a.pending_export(&dek).unwrap().unwrap();
        let blob_b = b.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.mark_persisted();
        a.apply_remote(&dek, &blob_b).unwrap();
        b.apply_remote(&dek, &blob_a).unwrap();

        assert_eq!(a.fingerprint(), b.fingerprint(), "replicas must converge");
        let refs = a.focus_refs();
        assert_eq!(refs.len(), 2);
        assert!(refs.contains(&x) && refs.contains(&y));
    }

    #[test]
    fn fingerprint_includes_focus_membership_and_order() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let x = a.add_item(LIST_INBOX, "x").unwrap();
        let y = a.add_item(LIST_INBOX, "y").unwrap();
        let z = a.add_item(LIST_INBOX, "z").unwrap();
        let b = sync_fresh_peer(&mut a, &dek);
        assert_eq!(a.fingerprint(), b.fingerprint());

        // Adding a focus ref diverges the hash.
        a.add_to_focus(&x, usize::MAX).unwrap();
        assert_ne!(a.fingerprint(), b.fingerprint(), "focus membership hashed");

        // Curated order is hashed too.
        a.add_to_focus(&y, usize::MAX).unwrap();
        a.add_to_focus(&z, usize::MAX).unwrap();
        let before = a.fingerprint();
        a.move_in_focus(&z, 0).unwrap();
        assert_ne!(a.fingerprint(), before, "focus order hashed");
    }

    // ---- notes as mergeable LoroText (spec/notes-plan.md Phase 1) ----

    /// Push every uncaptured op both ways: `a`'s pending blob to `b`,
    /// then `b`'s to `a`. Events on both sides are left in place.
    fn exchange(a: &mut Doc, b: &mut Doc, dek: &Dek) {
        if let Some(blob) = a.pending_export(dek).unwrap() {
            b.apply_remote(dek, &blob).unwrap();
        }
        a.mark_persisted();
        if let Some(blob) = b.pending_export(dek).unwrap() {
            a.apply_remote(dek, &blob).unwrap();
        }
        b.mark_persisted();
    }

    fn notes_container_count(doc: &Doc, id: &str) -> usize {
        let map = doc.find_item(id).unwrap();
        let mut n = 0;
        map.for_each(|k, v| {
            if k == KEY_NOTES && matches!(v, ValueOrContainer::Container(_)) {
                n += 1;
            }
        });
        n
    }

    #[test]
    fn notes_first_writes_on_two_peers_merge_into_one_text() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "item").unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);

        // Neither peer has a notes container yet; both create one
        // offline. Mergeable ids make it the same container.
        set_notes(&a, &id, "from a");
        set_notes(&b, &id, "from b");
        exchange(&mut a, &mut b, &dek);

        let na = a.get_item(&id).unwrap().notes;
        let nb = b.get_item(&id).unwrap().notes;
        assert_eq!(na, nb, "peers converge");
        assert!(na.contains("from a") && na.contains("from b"), "got {na:?}");
        assert_eq!(notes_container_count(&a, &id), 1);
        assert_eq!(notes_container_count(&b, &id), 1);
        assert_eq!(a.fingerprint(), b.fingerprint());
    }

    #[test]
    fn notes_edits_to_different_regions_both_survive() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "item").unwrap();
        set_notes(&a, &id, "alpha\nbeta");
        let mut b = sync_fresh_peer(&mut a, &dek);

        set_notes(&a, &id, "ALPHA\nbeta");
        set_notes(&b, &id, "alpha\nBETA");
        exchange(&mut a, &mut b, &dek);

        assert_eq!(a.get_item(&id).unwrap().notes, "ALPHA\nBETA");
        assert_eq!(b.get_item(&id).unwrap().notes, "ALPHA\nBETA");
    }

    #[test]
    fn notes_same_region_edits_merge_character_wise() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "item").unwrap();
        set_notes(&a, &id, "hello");
        let mut b = sync_fresh_peer(&mut a, &dek);

        set_notes(&a, &id, "hello world");
        set_notes(&b, &id, "hello there");
        exchange(&mut a, &mut b, &dek);

        let na = a.get_item(&id).unwrap().notes;
        assert_eq!(na, b.get_item(&id).unwrap().notes);
        assert!(na.starts_with("hello"), "got {na:?}");
        assert!(
            na.contains(" world") && na.contains(" there"),
            "nothing dropped: {na:?}"
        );
    }

    #[test]
    fn remote_notes_edit_translates_to_one_surgical_event() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "item").unwrap();
        let other = a.add_item(LIST_INBOX, "other").unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);

        // First write: marker op on the item map plus the text insert.
        set_notes(&a, &id, "first");
        let blob = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.apply_remote(&dek, &blob).unwrap();
        let evs = b.drain_events();
        assert_eq!(
            evs,
            vec![AppEvent::ItemNotesChanged {
                id: id.clone(),
                notes: "first".into(),
            }],
            "first write: {evs:?}"
        );

        // Second write: only the text container changes. This is the
        // `LoroDiff::Text` classifier arm; without it the frame is
        // opaque and forces a FullResync.
        set_notes(&a, &id, "first, then more");
        let blob = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.apply_remote(&dek, &blob).unwrap();
        let evs = b.drain_events();
        assert_eq!(
            evs,
            vec![AppEvent::ItemNotesChanged {
                id: id.clone(),
                notes: "first, then more".into(),
            }],
            "text-only write: {evs:?}"
        );
        assert_eq!(b.get_item(&other).unwrap().notes, "");
        assert_eq!(a.fingerprint(), b.fingerprint());
    }

    #[test]
    fn notes_clear_keeps_key_and_concurrent_append_survives() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "item").unwrap();
        set_notes(&a, &id, "hello");
        let mut b = sync_fresh_peer(&mut a, &dek);

        set_notes(&a, &id, "");
        assert_eq!(
            notes_container_count(&a, &id),
            1,
            "clear deletes content, never the key"
        );
        assert_eq!(a.get_item(&id).unwrap().notes, "");
        set_notes(&b, &id, "hello world");
        exchange(&mut a, &mut b, &dek);

        assert_eq!(a.get_item(&id).unwrap().notes, " world");
        assert_eq!(b.get_item(&id).unwrap().notes, " world");
    }

    #[test]
    fn notes_clear_then_type_yields_only_the_typed_text() {
        // The resurface bug a key-delete design would have: `hello`
        // cleared, then `h` typed, must read `h` on every peer, not
        // `hhello`.
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "item").unwrap();
        set_notes(&a, &id, "hello");
        let mut b = sync_fresh_peer(&mut a, &dek);

        set_notes(&a, &id, "");
        set_notes(&a, &id, "h");
        exchange(&mut a, &mut b, &dek);

        assert_eq!(a.get_item(&id).unwrap().notes, "h");
        assert_eq!(b.get_item(&id).unwrap().notes, "h");
        assert_eq!(a.fingerprint(), b.fingerprint());
    }

    #[test]
    fn notes_unchanged_write_is_a_no_op() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "item").unwrap();
        set_notes(&doc, &id, "same");
        let _ = doc.drain_events();
        let vv = doc.inner.oplog_vv();

        // An empty delta, and one made only of zero-length steps.
        doc.apply_notes_delta(&id, &[]).unwrap();
        doc.apply_notes_delta(&id, &[d_retain(4), d_insert(""), d_delete(0)])
            .unwrap();
        assert!(doc.drain_events().is_empty());
        assert_eq!(doc.inner.oplog_vv(), vv, "no ops written");
    }

    #[test]
    fn v3_json_export_imports_into_v4_with_notes() {
        // The JSON shape did not change across v3 -> v4 (notes is a
        // string in both), so a v3 export imports as-is.
        let src = Doc::new().unwrap();
        let a = src.add_item(LIST_INBOX, "alpha").unwrap();
        set_notes(&src, &a, "  keep my\nnotes  ");
        let json = src.export_json_string();

        let dst = Doc::new().unwrap();
        dst.import_json_str(&json).unwrap();
        let items: Vec<ItemView> = dst.iter_items().collect();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].notes, "keep my\nnotes");
        assert_eq!(notes_container_count(&dst, &items[0].id), 1);
        // Round trip again: hashes of the two imported docs agree on
        // notes content (ids are regenerated, so compare views).
        let again = Doc::new().unwrap();
        again.import_json_str(&dst.export_json_string()).unwrap();
        let v: Vec<ItemView> = again.iter_items().collect();
        assert_eq!(v[0].notes, items[0].notes);
    }

    // ---- notes delta bridge (spec/notes-plan.md Phase 2) ----

    /// Whole-value notes write for tests: the UTF-16 prefix / suffix diff
    /// against the current text as one `apply_notes_delta`, the same
    /// shape the web store's `setItemNotes` sends.
    fn set_notes(doc: &Doc, id: &str, notes: &str) {
        let cur: Vec<u16> = doc.get_item(id).unwrap().notes.encode_utf16().collect();
        let new: Vec<u16> = notes.encode_utf16().collect();
        let mut prefix = 0;
        while prefix < cur.len() && prefix < new.len() && cur[prefix] == new[prefix] {
            prefix += 1;
        }
        if prefix > 0
            && prefix < cur.len().min(new.len())
            && (0xd800..=0xdbff).contains(&cur[prefix - 1])
        {
            prefix -= 1;
        }
        let mut suffix = 0;
        while suffix < cur.len() - prefix
            && suffix < new.len() - prefix
            && cur[cur.len() - 1 - suffix] == new[new.len() - 1 - suffix]
        {
            suffix += 1;
        }
        if suffix > 0 && (0xdc00..=0xdfff).contains(&cur[cur.len() - suffix]) {
            suffix -= 1;
        }
        let mut delta = Vec::new();
        if prefix > 0 {
            delta.push(NotesDeltaOp::Retain { retain: prefix });
        }
        let deleted = cur.len() - prefix - suffix;
        if deleted > 0 {
            delta.push(NotesDeltaOp::Delete { delete: deleted });
        }
        let inserted = String::from_utf16(&new[prefix..new.len() - suffix]).unwrap();
        if !inserted.is_empty() {
            delta.push(NotesDeltaOp::Insert { insert: inserted });
        }
        doc.apply_notes_delta(id, &delta).unwrap();
    }

    fn d_retain(n: usize) -> NotesDeltaOp {
        NotesDeltaOp::Retain { retain: n }
    }
    fn d_insert(s: &str) -> NotesDeltaOp {
        NotesDeltaOp::Insert {
            insert: s.to_string(),
        }
    }
    fn d_delete(n: usize) -> NotesDeltaOp {
        NotesDeltaOp::Delete { delete: n }
    }

    fn notes_deltas(evs: &[AppEvent]) -> Vec<(String, Vec<NotesDeltaOp>)> {
        evs.iter()
            .filter_map(|e| match e {
                AppEvent::ItemNotesDelta { id, delta } => Some((id.clone(), delta.clone())),
                _ => None,
            })
            .collect()
    }

    #[test]
    fn notes_delta_ops_serialise_in_quill_shape() {
        let ops = vec![d_retain(2), d_insert("hi"), d_delete(1)];
        let json = serde_json::to_string(&ops).unwrap();
        assert_eq!(json, r#"[{"retain":2},{"insert":"hi"},{"delete":1}]"#);
        let back: Vec<NotesDeltaOp> = serde_json::from_str(&json).unwrap();
        assert_eq!(back, ops);
    }

    #[test]
    fn apply_notes_delta_edits_in_utf16_units() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "item").unwrap();
        doc.apply_notes_delta(&id, &[d_insert("a😀b")]).unwrap();
        assert_eq!(doc.get_item(&id).unwrap().notes, "a😀b");
        // 😀 is one scalar, two UTF-16 units: an editor offset of 3 is
        // after it.
        doc.apply_notes_delta(&id, &[d_retain(3), d_insert("X")])
            .unwrap();
        assert_eq!(doc.get_item(&id).unwrap().notes, "a😀Xb");
        doc.apply_notes_delta(&id, &[d_retain(1), d_delete(2)])
            .unwrap();
        assert_eq!(doc.get_item(&id).unwrap().notes, "aXb");
        let evs = doc.drain_events();
        assert!(
            evs.iter()
                .all(|e| !matches!(e, AppEvent::ItemNotesDelta { .. })),
            "local applies never echo a delta: {evs:?}"
        );
        assert_eq!(
            evs.iter()
                .filter(|e| matches!(e, AppEvent::ItemNotesChanged { .. }))
                .count(),
            3,
            "{evs:?}"
        );
    }

    #[test]
    fn apply_notes_delta_rejects_bad_deltas_whole() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "item").unwrap();
        doc.apply_notes_delta(&id, &[d_insert("a😀b")]).unwrap();
        let vv = doc.inner.oplog_vv();
        // Split the surrogate pair.
        let err = doc
            .apply_notes_delta(&id, &[d_retain(2), d_insert("X")])
            .unwrap_err();
        assert!(matches!(err, DocError::Invalid(_)), "{err:?}");
        // Retain past the end, after a valid first step.
        let err = doc
            .apply_notes_delta(&id, &[d_insert("ok"), d_retain(9), d_insert("X")])
            .unwrap_err();
        assert!(matches!(err, DocError::Invalid(_)), "{err:?}");
        let err = doc
            .apply_notes_delta(&id, &[d_retain(1), d_delete(1)])
            .unwrap_err();
        assert!(matches!(err, DocError::Invalid(_)), "{err:?}");
        assert_eq!(doc.get_item(&id).unwrap().notes, "a😀b");
        assert_eq!(doc.inner.oplog_vv(), vv, "nothing written");
    }

    #[test]
    fn notes_delta_commits_are_excluded_from_workspace_undo() {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "item").unwrap();
        doc.apply_notes_delta(&id, &[d_insert("typed")]).unwrap();
        let _ = doc.drain_events();
        // The only undoable step is the add; the notes commit is skipped.
        assert!(doc.undo().unwrap());
        assert!(doc.get_item(&id).is_none());
        assert!(!doc.can_undo());
    }

    /// Notes formatted on 2026-12-21 carry Loro marks, whose styles
    /// this version doesn't configure (`spec/notes-plan.md` §4): they
    /// read, edit, stream and reload as the plain text they hold.
    #[test]
    fn notes_with_marks_of_the_rich_text_version_stay_editable() {
        use loro::{ExpandType, StyleConfig, StyleConfigMap};
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let mut styles = StyleConfigMap::new();
        for (key, expand) in [("bold", ExpandType::After), ("line", ExpandType::None)] {
            styles.insert(key.into(), StyleConfig { expand });
        }
        a.inner.config_text_style(styles);
        let id = a.add_item(LIST_INBOX, "item").unwrap();
        set_notes(&a, &id, "one two\n");
        let text = a
            .find_item(&id)
            .unwrap()
            .ensure_mergeable_text(KEY_NOTES)
            .unwrap();
        text.mark_utf16(0..3, "bold", true).unwrap();
        text.mark_utf16(7..8, "line", "check").unwrap();
        a.inner.commit();

        let mut b = sync_fresh_peer(&mut a, &dek);
        assert_eq!(b.subscribe_notes(&id).unwrap(), "one two\n");
        b.apply_notes_delta(&id, &[d_retain(2), d_insert("X"), d_retain(4), d_delete(1)])
            .unwrap();
        assert_eq!(b.get_item(&id).unwrap().notes, "onXe tw\n");

        // A mark and an edit arriving from the other version.
        text.mark_utf16(4..7, "bold", true).unwrap();
        a.inner.commit();
        a.apply_notes_delta(&id, &[d_insert("# ")]).unwrap();
        exchange(&mut a, &mut b, &dek);
        assert_eq!(b.get_item(&id).unwrap().notes, "# onXe tw\n");

        let again = Doc::load(&b.save().unwrap()).unwrap();
        assert_eq!(again.get_item(&id).unwrap().notes, "# onXe tw\n");
        again.apply_notes_delta(&id, &[d_retain(4), d_insert("!")]).unwrap();
        assert_eq!(again.get_item(&id).unwrap().notes, "# on!Xe tw\n");
    }

    #[test]
    fn remote_notes_edit_streams_a_utf16_delta_to_subscribers() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "item").unwrap();
        let other = a.add_item(LIST_INBOX, "other").unwrap();
        set_notes(&a, &id, "a😀b");
        set_notes(&a, &other, "x");
        let mut b = sync_fresh_peer(&mut a, &dek);

        assert_eq!(b.subscribe_notes(&id).unwrap(), "a😀b");
        a.apply_notes_delta(&id, &[d_retain(4), d_insert("!")])
            .unwrap();
        set_notes(&a, &other, "xy");
        exchange(&mut a, &mut b, &dek);

        let evs = b.drain_events();
        assert!(!evs.contains(&AppEvent::FullResync), "{evs:?}");
        assert_eq!(
            notes_deltas(&evs),
            vec![(id.clone(), vec![d_retain(4), d_insert("!")])],
            "subscribed item streams, unsubscribed does not: {evs:?}"
        );
        assert!(evs.contains(&AppEvent::ItemNotesChanged {
            id: other.clone(),
            notes: "xy".into()
        }));
        assert_eq!(b.get_item(&id).unwrap().notes, "a😀b!");

        // Unsubscribe: no more deltas, whole-string events continue.
        b.unsubscribe_notes(&id);
        a.apply_notes_delta(&id, &[d_delete(1)]).unwrap();
        exchange(&mut a, &mut b, &dek);
        let evs = b.drain_events();
        assert!(notes_deltas(&evs).is_empty(), "{evs:?}");
        assert!(evs.contains(&AppEvent::ItemNotesChanged {
            id: id.clone(),
            notes: "😀b!".into()
        }));
    }

    #[test]
    fn remote_delta_converts_against_the_locally_advanced_shadow() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let id = a.add_item(LIST_INBOX, "item").unwrap();
        set_notes(&a, &id, "hello");
        let mut b = sync_fresh_peer(&mut a, &dek);

        // a's editor is open; a types at the end while b prepends
        // offline. The shadow on a must already include a's own edit
        // when b's insert is converted.
        a.subscribe_notes(&id).unwrap();
        a.apply_notes_delta(&id, &[d_retain(5), d_insert(" a")])
            .unwrap();
        b.apply_notes_delta(&id, &[d_insert("😀 ")]).unwrap();
        let _ = a.drain_events();
        exchange(&mut a, &mut b, &dek);

        assert_eq!(a.get_item(&id).unwrap().notes, "😀 hello a");
        let evs = a.drain_events();
        assert_eq!(
            notes_deltas(&evs),
            vec![(id.clone(), vec![d_insert("😀 ")])],
            "{evs:?}"
        );
        // A follow-up remote edit after the emoji still converts in
        // UTF-16 (😀 = 2 units): b appends after "hello".
        b.apply_notes_delta(&id, &[d_retain(8), d_insert("!")])
            .unwrap();
        exchange(&mut a, &mut b, &dek);
        assert_eq!(a.get_item(&id).unwrap().notes, "😀 hello! a");
        let evs = a.drain_events();
        assert_eq!(
            notes_deltas(&evs),
            vec![(id.clone(), vec![d_retain(8), d_insert("!")])],
            "{evs:?}"
        );
    }

    #[test]
    fn utf16_conversion_and_compose_helpers() {
        // Scalar delta over "a😀b": retain 2 scalars (a, 😀) = 3 units.
        let scalar = vec![
            TextDelta::Retain {
                retain: 2,
                attributes: None,
            },
            TextDelta::Insert {
                insert: "X".into(),
                attributes: None,
            },
            TextDelta::Delete { delete: 1 },
        ];
        let (ops, post) = utf16_delta_from_scalar("a😀b", &scalar).unwrap();
        assert_eq!(ops, vec![d_retain(3), d_insert("X"), d_delete(1)]);
        assert_eq!(post, "a😀X");
        // Out of step: retain past the shadow.
        assert!(utf16_delta_from_scalar("ab", &scalar).is_none());

        assert_eq!(replace_delta("a😀", "z"), vec![d_delete(3), d_insert("z")]);
        assert!(replace_delta("same", "same").is_empty());
        assert_eq!(replace_delta("", "new"), vec![d_insert("new")]);

        // compose: insert "ab" at 0, then delete 1 at 0 -> insert "b".
        let c = compose_utf16_deltas(&[d_insert("ab")], &[d_delete(1)]);
        assert_eq!(c, vec![d_insert("b")]);
        // retain 2 + insert "X", then retain 1 + delete 1 (deletes the
        // original 2nd char) -> retain 1, delete 1, insert "X".
        let c = compose_utf16_deltas(&[d_retain(2), d_insert("X")], &[d_retain(1), d_delete(1)]);
        assert_eq!(c, vec![d_retain(1), d_delete(1), d_insert("X")]);
        // Applying compose(a, b) equals applying a then b.
        let apply = |text: &str, ops: &[NotesDeltaOp]| -> String {
            let units: Vec<u16> = text.encode_utf16().collect();
            let mut out: Vec<u16> = Vec::new();
            let mut pos = 0;
            for op in ops {
                match op {
                    NotesDeltaOp::Retain { retain } => {
                        out.extend(&units[pos..pos + retain]);
                        pos += retain;
                    }
                    NotesDeltaOp::Delete { delete } => pos += delete,
                    NotesDeltaOp::Insert { insert } => out.extend(insert.encode_utf16()),
                }
            }
            out.extend(&units[pos..]);
            String::from_utf16(&out).unwrap()
        };
        let a_ops = vec![d_retain(2), d_insert("XY"), d_delete(1)];
        let b_ops = vec![
            d_retain(1),
            d_delete(2),
            d_insert("q"),
            d_retain(1),
            d_insert("!"),
        ];
        let via_two = apply(&apply("hello", &a_ops), &b_ops);
        let via_one = apply("hello", &compose_utf16_deltas(&a_ops, &b_ops));
        assert_eq!(via_one, via_two);
    }

    // ---- Inbox as a queue (spec/inbox-plan.md) ----

    /// Write an i64 register straight onto an item map, commit, and
    /// rebuild: how these tests pin `created_at` / `inbox_at` so the
    /// queue order doesn't hang on same-millisecond ties.
    fn poke_i64(doc: &Doc, id: &str, key: &str, value: i64) {
        doc.find_item(id).unwrap().insert(key, value).unwrap();
        doc.inner.commit();
        doc.rebuild_index();
    }

    /// Three Inbox captures pinned to `created_at` 1000, 2000, 3000.
    fn inbox_abc(doc: &Doc) -> (String, String, String) {
        let a = doc.add_item(LIST_INBOX, "a").unwrap();
        let b = doc.add_item(LIST_INBOX, "b").unwrap();
        let c = doc.add_item(LIST_INBOX, "c").unwrap();
        poke_i64(doc, &a, KEY_CREATED_AT, 1000);
        poke_i64(doc, &b, KEY_CREATED_AT, 2000);
        poke_i64(doc, &c, KEY_CREATED_AT, 3000);
        (a, b, c)
    }

    #[test]
    fn inbox_capture_writes_no_entry_and_sorts_by_created_at() {
        let doc = Doc::new().unwrap();
        let (a, b, c) = inbox_abc(&doc);
        assert_eq!(doc.order_list(LIST_INBOX).len(), 0);
        assert_eq!(
            doc.open_item_ids(LIST_INBOX),
            vec![a.clone(), b.clone(), c.clone()]
        );
        // The order follows `created_at`, not capture order.
        poke_i64(&doc, &a, KEY_CREATED_AT, 4000);
        assert_eq!(
            doc.open_item_ids(LIST_INBOX),
            vec![b.clone(), c.clone(), a.clone()]
        );
        // A requested index is ignored: a fresh capture is the newest.
        let d = doc.add_item_at(LIST_INBOX, "d", 0).unwrap();
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![b, c, a, d.clone()]);
        assert_eq!(doc.order_list(LIST_INBOX).len(), 0);
        assert_eq!(doc.get_item(&d).unwrap().inbox_at, None);
        assert_open_projection_matches_doc(&doc);
    }

    fn has_location(doc: &Doc, id: &str) -> bool {
        doc.find_item(id).unwrap().get(KEY_LOCATION).is_some()
    }

    /// Inbox is the absence of a list: capture, a move in, a list delete
    /// and an adopt into Inbox leave no `location`; a move out writes it.
    #[test]
    fn inbox_items_carry_no_location() {
        let doc = Doc::new().unwrap();
        let list = doc.add_list("L").unwrap();
        let captured = doc.add_item(LIST_INBOX, "captured").unwrap();
        assert!(!has_location(&doc, &captured));

        let moved = doc.add_item(&list, "moved").unwrap();
        assert!(has_location(&doc, &moved));
        doc.move_item(&moved, LIST_INBOX, 0).unwrap();
        assert!(!has_location(&doc, &moved));
        assert_open_projection_matches_doc(&doc);

        doc.move_item(&captured, &list, 0).unwrap();
        assert!(has_location(&doc, &captured));
        assert_eq!(doc.get_item(&captured).unwrap().list_id, list);
        assert_open_projection_matches_doc(&doc);

        // Undo puts the location back; redo takes it away again.
        doc.forget_undo();
        doc.move_item(&captured, LIST_INBOX, 0).unwrap();
        assert!(doc.undo().unwrap());
        assert!(has_location(&doc, &captured));
        assert_eq!(doc.open_item_ids(&list), vec![captured.clone()]);
        assert_open_projection_matches_doc(&doc);
        assert!(doc.redo().unwrap());
        assert!(!has_location(&doc, &captured));
        assert_open_projection_matches_doc(&doc);

        let gone = doc.add_list("Gone").unwrap();
        let in_gone = doc.add_item(&gone, "x").unwrap();
        doc.delete_list(&gone, DeleteListMode::ToInbox).unwrap();
        assert!(!has_location(&doc, &in_gone));

        let other = Doc::new().unwrap();
        let exported = doc.export_items(&[in_gone.as_str()]).unwrap();
        other.adopt_items(&exported, LIST_INBOX, 0).unwrap();
        assert!(!has_location(&other, &in_gone));
        assert_eq!(other.open_item_ids(LIST_INBOX), vec![in_gone]);
    }

    /// A remote move into Inbox (a key delete) and back out translate
    /// surgically and keep the index equal to a rebuild.
    #[test]
    fn remote_location_delete_moves_into_inbox() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let list = a.add_list("L").unwrap();
        let x = a.add_item(&list, "x").unwrap();
        let mut b = sync_fresh_peer(&mut a, &dek);
        let _ = b.drain_events();

        a.move_item(&x, LIST_INBOX, 0).unwrap();
        exchange(&mut a, &mut b, &dek);
        assert_eq!(b.get_item(&x).unwrap().list_id, LIST_INBOX);
        assert_eq!(b.open_item_ids(LIST_INBOX), vec![x.clone()]);
        assert!(b.open_item_ids(&list).is_empty());
        let evs = b.drain_events();
        assert!(!evs.contains(&AppEvent::FullResync), "{evs:?}");
        assert!(
            evs.iter().any(|e| matches!(e,
                AppEvent::ItemListChanged { id, list_id, .. }
                    if id == &x && list_id == LIST_INBOX)),
            "{evs:?}"
        );
        assert_open_projection_matches_doc(&b);

        a.move_item(&x, &list, 0).unwrap();
        exchange(&mut a, &mut b, &dek);
        assert_eq!(b.open_item_ids(&list), vec![x]);
        assert!(b.open_item_ids(LIST_INBOX).is_empty());
        assert_eq!(a.fingerprint(), b.fingerprint());
        assert_open_projection_matches_doc(&b);
    }

    #[test]
    fn move_into_inbox_stamps_inbox_at_and_goes_to_the_end() {
        let doc = Doc::new().unwrap();
        let list = doc.add_list("L").unwrap();
        let (a, b, _) = inbox_abc(&doc);
        let old = doc.add_item(&list, "old").unwrap();
        poke_i64(&doc, &old, KEY_CREATED_AT, 1);
        let _ = doc.drain_events();

        let before = now_millis();
        doc.move_item(&old, LIST_INBOX, 0).unwrap();
        let view = doc.get_item(&old).unwrap();
        assert_eq!(view.list_id, LIST_INBOX);
        assert!(view.inbox_at.is_some_and(|t| t >= before));
        let open = doc.open_item_ids(LIST_INBOX);
        assert_eq!(open.last(), Some(&old), "lands at the end, not index 0");
        assert_eq!(open[..2], [a, b]);
        assert_eq!(doc.order_list(LIST_INBOX).len(), 0, "no entry written");
        assert_eq!(doc.order_list(&list).len(), 0, "source entry removed");
        let evs = doc.drain_events();
        assert!(
            evs.iter().any(|e| matches!(e,
                AppEvent::ItemListChanged { id, list_id, open_index }
                    if id == &old && list_id == LIST_INBOX && *open_index == Some(3))),
            "{evs:?}"
        );
        assert_open_projection_matches_doc(&doc);

        // Moving out leaves the stale stamp, which is ignored there.
        doc.move_item(&old, &list, 0).unwrap();
        assert!(doc.get_item(&old).unwrap().inbox_at.is_some());
        assert_eq!(doc.open_item_ids(&list), vec![old]);
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn restore_and_undone_keep_the_queue_position() {
        let doc = Doc::new().unwrap();
        let (a, b, c) = inbox_abc(&doc);
        let want = vec![a, b.clone(), c];
        doc.set_item_binned(&b, true).unwrap();
        assert_open_projection_matches_doc(&doc);
        doc.set_item_binned(&b, false).unwrap();
        assert_eq!(doc.open_item_ids(LIST_INBOX), want);
        doc.set_item_done(&b, true).unwrap();
        doc.set_item_done(&b, false).unwrap();
        assert_eq!(doc.open_item_ids(LIST_INBOX), want);
        assert_eq!(doc.get_item(&b).unwrap().inbox_at, None);
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn reorder_within_inbox_is_refused() {
        let doc = Doc::new().unwrap();
        let (a, b, c) = inbox_abc(&doc);
        assert!(matches!(
            doc.move_item(&a, LIST_INBOX, 2).unwrap_err(),
            DocError::Invalid(_)
        ));
        doc.set_item_done(&c, true).unwrap();
        assert!(matches!(
            doc.move_item(&c, LIST_INBOX, 0).unwrap_err(),
            DocError::Invalid(_)
        ));
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![a, b]);
        assert_eq!(doc.get_item(&c).unwrap().inbox_at, None);
    }

    #[test]
    fn delete_list_to_inbox_relocates_and_undoes_in_one_step() {
        let doc = Doc::new().unwrap();
        let list = doc.add_list("Errands").unwrap();
        let earlier = doc.add_item(LIST_INBOX, "earlier").unwrap();
        poke_i64(&doc, &earlier, KEY_CREATED_AT, 1000);
        let o1 = doc.add_item(&list, "o1").unwrap();
        let o2 = doc.add_item(&list, "o2").unwrap();
        let done = doc.add_item(&list, "done").unwrap();
        let binned = doc.add_item(&list, "binned").unwrap();
        poke_i64(&doc, &o1, KEY_CREATED_AT, 5000);
        poke_i64(&doc, &o2, KEY_CREATED_AT, 3000);
        doc.set_item_done(&done, true).unwrap();
        doc.set_item_binned(&binned, true).unwrap();
        let binned_at = doc.get_item(&binned).unwrap().binned_at;
        assert_eq!(doc.open_item_ids(&list), vec![o1.clone(), o2.clone()]);

        doc.delete_list(&list, DeleteListMode::ToInbox).unwrap();
        assert!(doc.get_list_meta(&list).is_none());
        // Open items are open in Inbox, behind the earlier capture, in
        // `(now, created_at)` order: the deleted list's order is lost.
        assert_eq!(
            doc.open_item_ids(LIST_INBOX),
            vec![earlier.clone(), o2.clone(), o1.clone()]
        );
        let stamps: HashSet<Option<i64>> = [&o1, &o2, &done, &binned]
            .iter()
            .map(|id| doc.get_item(id).unwrap().inbox_at)
            .collect();
        assert_eq!(stamps.len(), 1, "one shared inbox_at");
        assert!(stamps.iter().all(Option::is_some));
        for id in [&o1, &o2, &done, &binned] {
            assert_eq!(doc.get_item(id).unwrap().list_id, LIST_INBOX);
        }
        assert_eq!(doc.done_item_ids(), vec![done.clone()]);
        assert!(doc.get_item(&done).unwrap().is_done());
        assert_eq!(doc.get_item(&binned).unwrap().binned_at, binned_at);
        assert_eq!(doc.binned_item_ids(), vec![binned.clone()]);
        assert_open_projection_matches_doc(&doc);

        assert!(doc.undo().unwrap());
        assert!(doc.get_list_meta(&list).is_some());
        assert_eq!(doc.open_item_ids(&list), vec![o1.clone(), o2.clone()]);
        assert_eq!(doc.open_item_ids(LIST_INBOX), vec![earlier]);
        for id in [&o1, &o2, &done, &binned] {
            let view = doc.get_item(id).unwrap();
            assert_eq!(view.list_id, list);
            assert_eq!(view.inbox_at, None);
        }
        assert!(doc.get_item(&done).unwrap().is_done());
        assert_open_projection_matches_doc(&doc);
    }

    #[test]
    fn delete_list_to_bin_bins_and_stamps() {
        let doc = Doc::new().unwrap();
        let list = doc.add_list("Errands").unwrap();
        let open = doc.add_item(&list, "open").unwrap();
        let done = doc.add_item(&list, "done").unwrap();
        let binned = doc.add_item(&list, "binned").unwrap();
        doc.set_item_done(&done, true).unwrap();
        doc.set_item_binned(&binned, true).unwrap();
        poke_i64(&doc, &binned, KEY_BINNED_AT, 1);

        doc.delete_list(&list, DeleteListMode::ToBin).unwrap();
        assert!(doc.open_item_ids(LIST_INBOX).is_empty());
        for id in [&open, &done, &binned] {
            let view = doc.get_item(id).unwrap();
            assert_eq!(view.list_id, LIST_INBOX);
            assert!(view.inbox_at.is_some());
        }
        assert!(doc.get_item(&open).unwrap().is_binned());
        assert_eq!(doc.get_item(&binned).unwrap().binned_at, Some(1));
        let done_view = doc.get_item(&done).unwrap();
        assert!(done_view.is_done(), "done-ness kept");
        assert!(!done_view.is_binned(), "closed items are not binned");

        // Cancelled is closed too: it lands in Inbox unbinned.
        let list = doc.add_list("Later").unwrap();
        let cancelled = doc.add_item(&list, "cancelled").unwrap();
        doc.set_item_lifecycle(&cancelled, ItemLifecycle::Cancelled)
            .unwrap();
        doc.delete_list(&list, DeleteListMode::ToBin).unwrap();
        let v = doc.get_item(&cancelled).unwrap();
        assert_eq!(v.list_id, LIST_INBOX);
        assert!(v.is_cancelled() && !v.is_binned());
        assert_open_projection_matches_doc(&doc);
    }

    /// Device A moves an item into X while device B deletes X: the item
    /// is an orphan, so it shows in Inbox on both, sorted by the
    /// `inbox_at` it already had. Undoing the delete on B brings it
    /// back into X.
    #[test]
    fn concurrent_move_into_deleted_list_lands_in_inbox_then_undo_restores() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let x = a.add_list("X").unwrap();
        let p = a.add_item(LIST_INBOX, "p").unwrap();
        let i = a.add_item(LIST_INBOX, "i").unwrap();
        let q = a.add_item(LIST_INBOX, "q").unwrap();
        poke_i64(&a, &p, KEY_CREATED_AT, 1000);
        poke_i64(&a, &i, KEY_CREATED_AT, 500);
        poke_i64(&a, &i, KEY_INBOX_AT, 2000);
        poke_i64(&a, &q, KEY_CREATED_AT, 3000);
        let mut b = sync_fresh_peer(&mut a, &dek);
        assert_eq!(
            b.open_item_ids(LIST_INBOX),
            vec![p.clone(), i.clone(), q.clone()]
        );

        a.move_item(&i, &x, 0).unwrap();
        b.delete_list(&x, DeleteListMode::ToInbox).unwrap();
        exchange(&mut a, &mut b, &dek);

        let want = vec![p.clone(), i.clone(), q.clone()];
        for doc in [&a, &b] {
            assert!(doc.get_list_meta(&x).is_none());
            assert_eq!(doc.get_item(&i).unwrap().list_id, LIST_INBOX);
            assert_eq!(doc.open_item_ids(LIST_INBOX), want);
            assert!(doc.all_items().iter().any(|v| v.id == i));
            assert_open_projection_matches_doc(doc);
        }
        assert_eq!(a.fingerprint(), b.fingerprint());

        assert!(b.undo().unwrap());
        exchange(&mut a, &mut b, &dek);
        for doc in [&a, &b] {
            assert!(doc.get_list_meta(&x).is_some());
            assert_eq!(doc.get_item(&i).unwrap().list_id, x);
            assert_eq!(doc.open_item_ids(&x), vec![i.clone()]);
            assert_eq!(doc.open_item_ids(LIST_INBOX), vec![p.clone(), q.clone()]);
            assert_open_projection_matches_doc(doc);
        }
        assert_eq!(a.fingerprint(), b.fingerprint());
    }

    /// Push entries for `ids` (in that order) into the dead
    /// `order/inbox`, as an old client that still ordered Inbox would.
    fn plant_inbox_entries(doc: &Doc, ids: &[&String]) {
        let placements: Vec<String> = {
            let guard = doc.item_index.lock().unwrap();
            ids.iter()
                .map(|id| guard.meta[*id].placement_id.clone())
                .collect()
        };
        let order = doc.order_list(LIST_INBOX);
        for (id, placement) in ids.iter().zip(placements) {
            order
                .push(
                    OrderEntry {
                        item_id: (*id).clone(),
                        placement_id: placement,
                    }
                    .encode()
                    .as_str(),
                )
                .unwrap();
        }
        doc.inner.commit();
    }

    #[test]
    fn populated_order_inbox_is_ignored_locally_and_remotely() {
        let dek = Dek::generate();
        let mut a = Doc::new().unwrap();
        let (x, y, z) = inbox_abc(&a);
        let mut b = sync_fresh_peer(&mut a, &dek);

        plant_inbox_entries(&a, &[&z, &x, &y]);
        a.rebuild_index();
        let want = vec![x.clone(), y.clone(), z.clone()];
        assert_eq!(a.open_item_ids(LIST_INBOX), want);
        assert_open_projection_matches_doc(&a);

        let blob = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.apply_remote(&dek, &blob).unwrap();
        let evs = b.drain_events();
        assert!(!evs.contains(&AppEvent::FullResync), "{evs:?}");
        assert_eq!(b.open_item_ids(LIST_INBOX), want);
        assert_open_projection_matches_doc(&b);
        assert_eq!(a.fingerprint(), b.fingerprint());

        // A fresh load reads the same queue.
        let loaded = Doc::load(&a.save().unwrap()).unwrap();
        assert_eq!(loaded.open_item_ids(LIST_INBOX), want);
    }

    #[test]
    fn reconcile_leaves_order_inbox_alone() {
        let doc = Doc::new().unwrap();
        let (a, b, _) = inbox_abc(&doc);
        plant_inbox_entries(&doc, &[&b, &a, &a]);
        doc.order_list(LIST_INBOX).push("ghost:stale").unwrap();
        doc.inner.commit();
        doc.rebuild_index();
        assert_eq!(doc.reconcile().unwrap(), 0);
        assert_eq!(doc.reconcile_with(Some(now_millis() + 60_000)).unwrap(), 0);
        assert_eq!(doc.order_list(LIST_INBOX).len(), 4);
        assert_open_projection_matches_doc(&doc);
    }
}

#[cfg(test)]
mod duplicate_list_rows {
    use super::*;

    /// Two peers import the same JSON file while both offline. Items
    /// are a map keyed by id, so the two inserts of one key collapse to
    /// one item (plus a stale order entry `reconcile` sweeps). Lists are
    /// a sequence of rows, so both rows survive the merge with the same
    /// id: the projection must show one list, id-keyed mutators must hit
    /// that same row, and `reconcile` must delete the other.
    #[test]
    fn concurrent_import_of_the_same_file_converges_to_one_list() {
        let dek = Dek::generate();
        let src = Doc::new().unwrap();
        let work = src.add_list("Work").unwrap();
        let alpha = src.add_item(&work, "alpha").unwrap();
        src.add_to_focus(&alpha, usize::MAX).unwrap();
        let export = src.export_json();

        let mut a = Doc::new().unwrap();
        a.add_item(LIST_INBOX, "seed").unwrap();
        let seed = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let mut b = Doc::empty();
        b.apply_remote(&dek, &seed).unwrap();

        a.import_json(&export).unwrap();
        b.import_json(&export).unwrap();
        let blob_a = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        let blob_b = b.pending_export(&dek).unwrap().unwrap();
        b.mark_persisted();
        a.apply_remote(&dek, &blob_b).unwrap();
        b.apply_remote(&dek, &blob_a).unwrap();
        assert_eq!(a.fingerprint(), b.fingerprint());

        // Raw container holds two rows for `work`; the projection one.
        assert_eq!(a.lists().len(), 2);
        assert_eq!(a.all_lists().len(), 1);
        assert_eq!(a.all_lists()[0].id, work);
        // Items collapsed to one, visible once, focused once.
        assert_eq!(a.iter_items().count(), 2);
        assert_eq!(a.open_item_ids(&work), vec![alpha.clone()]);
        assert_eq!(a.focus_refs(), vec![alpha.clone()]);

        // Id-keyed mutators and the projection agree on which row is
        // the list: renaming and archiving leave no second "Work".
        a.rename_list(&work, "Renamed").unwrap();
        a.set_list_archived(&work, true).unwrap();
        assert_eq!(a.all_lists()[0].name, "Renamed");
        assert!(a.active_lists().is_empty());

        // Reconcile deletes the duplicate row (and B's stale order entry
        // for alpha's losing placement), then has nothing left to do.
        let repairs = a.reconcile().unwrap();
        assert!(repairs >= 2, "duplicate row + stale entry, got {repairs}");
        assert_eq!(a.lists().len(), 1);
        assert_eq!(a.all_lists()[0].name, "Renamed");
        assert_eq!(a.reconcile().unwrap(), 0);

        // Converges on B too after exchanging the repairs.
        let blob_a = a.pending_export(&dek).unwrap().unwrap();
        a.mark_persisted();
        b.apply_remote(&dek, &blob_a).unwrap();
        assert_eq!(b.lists().len(), 1);
        assert_eq!(a.fingerprint(), b.fingerprint());
    }

    /// A duplicate row of *another* list must not skew a drop position
    /// computed against the active-only nav.
    #[test]
    fn move_list_ignores_duplicate_rows_of_other_lists() {
        let doc = Doc::new().unwrap();
        let x = doc.add_list("X").unwrap();
        let y = doc.add_list("Y").unwrap();
        let z = doc.add_list("Z").unwrap();
        // Forge a second row for X right after it, as a direct Loro
        // writer (or a concurrent import) could.
        let lists = doc.lists();
        let dup = lists.insert_container(1, LoroMap::new()).unwrap();
        dup.insert(KEY_ID, x.as_str()).unwrap();
        dup.insert(KEY_NAME, "X again").unwrap();
        dup.insert(KEY_CREATED_AT, 1i64).unwrap();
        doc.inner.commit();
        doc.rebuild_index();
        let names = |d: &Doc| {
            d.active_lists()
                .into_iter()
                .map(|l| l.name)
                .collect::<Vec<_>>()
        };
        assert_eq!(names(&doc), ["X", "Y", "Z"]);

        // Nav shows X Y Z; drop Z at active index 1 → X Z Y.
        doc.move_list(&z, 1).unwrap();
        assert_eq!(names(&doc), ["X", "Z", "Y"]);
        // And Y back to the front.
        doc.move_list(&y, 0).unwrap();
        assert_eq!(names(&doc), ["Y", "X", "Z"]);
        assert_eq!(doc.reconcile().unwrap(), 1);
        assert_eq!(names(&doc), ["Y", "X", "Z"]);
    }
}

#[cfg(test)]
mod cross_doc_move_tests {
    use super::*;

    fn docs() -> (Doc, Doc) {
        (Doc::new().unwrap(), Doc::new().unwrap())
    }

    #[test]
    fn move_preserves_id_and_fields_and_lands_at_index() {
        let (src, dst) = docs();
        let list = dst.add_list("Target").unwrap();
        let x = dst.add_item(&list, "x").unwrap();
        let y = dst.add_item(&list, "y").unwrap();
        let a = src.add_item(LIST_INBOX, "a").unwrap();
        let b = src.add_item(LIST_INBOX, "b").unwrap();
        let keep = src.add_item(LIST_INBOX, "keep").unwrap();
        src.set_item_when(&a, Some("2026-11-30T09:30")).unwrap();
        src.set_item_duration(&a, Some(45)).unwrap();
        src.apply_notes_delta(
            &a,
            &[NotesDeltaOp::Insert {
                insert: "  some notes\n".into(),
            }],
        )
        .unwrap();
        src.set_item_done(&b, true).unwrap();
        let before_a = src.get_item(&a).unwrap();
        let before_b = src.get_item(&b).unwrap();
        let _ = (src.drain_events(), dst.drain_events());

        move_items_across_docs(&src, &dst, &[&a, &b], &list, 1, None).unwrap();

        // Gone from the source, whatever the lifecycle; the rest stays.
        assert!(src.get_item(&a).is_none());
        assert!(src.get_item(&b).is_none());
        assert_eq!(src.open_item_ids(LIST_INBOX), vec![keep]);
        // Same ids, same fields, new list; the open one sits at index 1.
        let after_a = dst.get_item(&a).unwrap();
        assert_eq!(
            after_a,
            ItemView {
                list_id: list.clone(),
                ..before_a
            }
        );
        let after_b = dst.get_item(&b).unwrap();
        assert_eq!(
            after_b,
            ItemView {
                list_id: list.clone(),
                ..before_b
            }
        );
        assert!(after_b.is_done(), "a Done item stays Done");
        assert_eq!(dst.open_item_ids(&list), vec![x, a.clone(), y]);

        let removed: Vec<String> = src
            .drain_events()
            .into_iter()
            .filter_map(|e| match e {
                AppEvent::ItemRemoved { id } => Some(id),
                _ => None,
            })
            .collect();
        assert_eq!(removed, vec![a.clone(), b.clone()]);
        let added: Vec<String> = dst
            .drain_events()
            .into_iter()
            .filter_map(|e| match e {
                AppEvent::ItemAdded { id, .. } => Some(id),
                _ => None,
            })
            .collect();
        assert_eq!(added.len(), 2);
        assert!(added.contains(&a) && added.contains(&b));
    }

    #[test]
    fn a_binned_item_lands_restored() {
        let (src, dst) = docs();
        let a = src.add_item(LIST_INBOX, "a").unwrap();
        src.set_item_binned(&a, true).unwrap();
        move_items_across_docs(&src, &dst, &[&a], LIST_INBOX, 0, None).unwrap();
        let it = dst.get_item(&a).unwrap();
        assert!(!it.is_binned());
        assert!(it.is_open());
        assert!(src.binned_items().is_empty());
    }

    #[test]
    fn adopt_rejects_an_id_already_present_and_moves_nothing() {
        let (src, dst) = docs();
        let a = src.add_item(LIST_INBOX, "a").unwrap();
        let b = src.add_item(LIST_INBOX, "b").unwrap();
        // The same id in both docs: what two devices moving one item to
        // different docs leave behind.
        dst.adopt_items(&src.export_items(&[&a]).unwrap(), LIST_INBOX, 0)
            .unwrap();
        let err = move_items_across_docs(&src, &dst, &[&b, &a], LIST_INBOX, 0, None).unwrap_err();
        assert!(matches!(err, DocError::Invalid(_)));
        assert!(src.get_item(&a).is_some() && src.get_item(&b).is_some());
        assert!(dst.get_item(&b).is_none());
    }

    #[test]
    fn adopt_keeps_the_movers_own_assignment_and_drops_anyone_elses() {
        let (src, mut dst) = docs();
        dst.set_author(Some("acct-me"));
        let mine = src.add_item(LIST_INBOX, "mine").unwrap();
        let theirs = src.add_item(LIST_INBOX, "theirs").unwrap();
        src.set_item_assignee(&mine, Some("acct-me")).unwrap();
        src.set_item_assignee(&theirs, Some("acct-other")).unwrap();
        move_items_across_docs(&src, &dst, &[&mine, &theirs], LIST_INBOX, 0, None).unwrap();
        assert_eq!(
            dst.get_item(&mine).unwrap().assignee.as_deref(),
            Some("acct-me")
        );
        assert_eq!(dst.get_item(&theirs).unwrap().assignee, None);
    }

    #[test]
    fn unknown_target_list_or_item_moves_nothing() {
        let (src, dst) = docs();
        let a = src.add_item(LIST_INBOX, "a").unwrap();
        let err = move_items_across_docs(&src, &dst, &[&a], "nope", 0, None).unwrap_err();
        assert!(matches!(err, DocError::ListNotFound(_)));
        let ghost = "0".repeat(32);
        let err =
            move_items_across_docs(&src, &dst, &[&a, &ghost], LIST_INBOX, 0, None).unwrap_err();
        assert!(matches!(err, DocError::ItemNotFound(_)));
        assert!(src.get_item(&a).is_some());
        assert!(dst.get_item(&a).is_none());
    }

    #[test]
    fn both_halves_undo_and_redo() {
        let (src, dst) = docs();
        let a = src.add_item(LIST_INBOX, "a").unwrap();
        let b = src.add_item(LIST_INBOX, "b").unwrap();
        let c = src.add_item(LIST_INBOX, "c").unwrap();
        src.apply_notes_delta(
            &b,
            &[NotesDeltaOp::Insert {
                insert: "notes".into(),
            }],
        )
        .unwrap();
        let before = src.get_item(&b).unwrap();

        move_items_across_docs(&src, &dst, &[&b], LIST_INBOX, 0, None).unwrap();
        let moved = dst.get_item(&b).unwrap();

        // Release is an ordinary undo step: the item comes back whole,
        // in its old slot.
        assert!(dst.undo().unwrap());
        assert!(src.undo().unwrap());
        assert!(dst.get_item(&b).is_none());
        assert_eq!(src.get_item(&b).unwrap(), before);
        assert_eq!(
            src.open_item_ids(LIST_INBOX),
            vec![a.clone(), b.clone(), c.clone()]
        );

        assert!(dst.redo().unwrap());
        assert!(src.redo().unwrap());
        assert!(src.get_item(&b).is_none());
        assert_eq!(dst.get_item(&b).unwrap(), moved);
        assert_eq!(src.open_item_ids(LIST_INBOX), vec![a, c]);
    }

    #[test]
    fn release_keeps_earlier_undo_history_and_forget_undo_drops_it() {
        let (src, dst) = docs();
        let a = src.add_item(LIST_INBOX, "a").unwrap();
        let b = src.add_item(LIST_INBOX, "b").unwrap();
        move_items_across_docs(&src, &dst, &[&b], LIST_INBOX, 0, None).unwrap();
        assert!(src.undo().unwrap(), "the release");
        assert!(src.undo().unwrap(), "the add before it");
        assert!(src.get_item(&b).is_none());
        assert!(src.get_item(&a).is_some());
        src.forget_undo();
        assert!(!src.can_undo() && !src.can_redo());
    }

    #[test]
    fn a_move_and_back_round_trips() {
        let (home, other) = docs();
        let a = home.add_item(LIST_INBOX, "a").unwrap();
        move_items_across_docs(&home, &other, &[&a], LIST_INBOX, 0, None).unwrap();
        move_items_across_docs(&other, &home, &[&a], LIST_INBOX, 0, None).unwrap();
        assert_eq!(home.get_item(&a).unwrap().text, "a");
        assert!(other.get_item(&a).is_none());
        // And it survives a save / load of each doc.
        let home2 = Doc::load(&home.save().unwrap()).unwrap();
        assert_eq!(home2.open_item_ids(LIST_INBOX), vec![a.clone()]);
        let other2 = Doc::load(&other.save().unwrap()).unwrap();
        assert!(other2.get_item(&a).is_none());
    }

    #[test]
    fn focus_follows_the_item_in_place() {
        let (home, work) = docs();
        let (work_id, side_id) = ("work", "side");
        let side = Doc::new().unwrap();
        let a = home.add_item(LIST_INBOX, "a").unwrap();
        let b = home.add_item(LIST_INBOX, "b").unwrap();
        let c = home.add_item(LIST_INBOX, "c").unwrap();
        home.add_to_focus_many(&[&a, &b, &c]).unwrap();
        let refs = |d: &Doc| -> Vec<(Option<String>, String)> {
            d.focus_entries()
                .into_iter()
                .map(|r| (r.doc_id, r.item_id))
                .collect()
        };
        let entry = |doc: Option<&str>, id: &str| (doc.map(str::to_string), id.to_string());

        // Home → shared: the local ref becomes foreign, same slot.
        let to_work = Some(FocusRetarget {
            home: &home,
            target_doc_id: Some(work_id),
        });
        move_items_across_docs(&home, &work, &[&b], LIST_INBOX, 0, to_work).unwrap();
        assert_eq!(
            refs(&home),
            vec![entry(None, &a), entry(Some(work_id), &b), entry(None, &c)]
        );

        // Shared → shared: Home is a third party; the ref is re-pointed.
        let to_side = Some(FocusRetarget {
            home: &home,
            target_doc_id: Some(side_id),
        });
        move_items_across_docs(&work, &side, &[&b], LIST_INBOX, 0, to_side).unwrap();
        assert_eq!(
            refs(&home),
            vec![entry(None, &a), entry(Some(side_id), &b), entry(None, &c)]
        );

        // Shared → Home: local again, and the lens shows it in its slot.
        let to_home = Some(FocusRetarget {
            home: &home,
            target_doc_id: None,
        });
        move_items_across_docs(&side, &home, &[&b], LIST_INBOX, 0, to_home).unwrap();
        assert_eq!(
            refs(&home),
            vec![entry(None, &a), entry(None, &b), entry(None, &c)]
        );
        assert_eq!(home.focus_refs(), vec![a.clone(), b.clone(), c.clone()]);

        // An unstarred item gains no entry.
        let d = home.add_item(LIST_INBOX, "d").unwrap();
        let to_work = Some(FocusRetarget {
            home: &home,
            target_doc_id: Some(work_id),
        });
        move_items_across_docs(&home, &work, &[&d], LIST_INBOX, 0, to_work).unwrap();
        assert_eq!(refs(&home).len(), 3);
    }

    #[test]
    fn home_undo_restores_the_local_focus_ref_with_the_item() {
        let (home, work) = docs();
        let a = home.add_item(LIST_INBOX, "a").unwrap();
        home.add_to_focus(&a, 0).unwrap();
        let focus = Some(FocusRetarget {
            home: &home,
            target_doc_id: Some("work"),
        });
        move_items_across_docs(&home, &work, &[&a], LIST_INBOX, 0, focus).unwrap();
        // Two Home commits (retarget, release), newest first.
        assert!(home.undo().unwrap());
        assert!(home.undo().unwrap());
        assert_eq!(home.focus_refs(), vec![a]);
    }
}

/// Nested lists (`spec/nested-lists-plan.md`): the projection, the
/// writes and their invariants across concurrent peers.
#[cfg(test)]
mod nested_lists {
    use super::*;
    use crate::crypto::Dek;

    fn parent_of(doc: &Doc, id: &str) -> Option<String> {
        doc.get_list_meta(id).unwrap().parent
    }

    /// Write a raw `parent` register, as another device (or a direct
    /// Loro writer) could, past `place_list`'s refusals.
    fn poke_parent(doc: &Doc, id: &str, parent: Option<&str>) {
        let (_, map) = doc.find_list(id).unwrap();
        match parent {
            Some(p) => map.insert(KEY_PARENT, p).unwrap(),
            None => {
                map.delete(KEY_PARENT).unwrap();
            }
        }
        doc.inner.commit();
    }

    /// Every op `from` holds that `to` lacks, imported into `to`.
    fn pull(to: &mut Doc, from: &Doc) {
        let bytes = from.export_updates_after(&to.oplog_vv()).unwrap();
        if !bytes.is_empty() {
            to.import_oplog_updates(&bytes).unwrap();
        }
    }

    fn sync(a: &mut Doc, b: &mut Doc) {
        pull(a, b);
        pull(b, a);
    }

    /// The sidebar tree as `(id, depth)` rows: each top-level active
    /// list followed by its active children, in `lists` order.
    fn tree(doc: &Doc) -> Vec<(String, u8)> {
        let active = doc.active_lists();
        let mut out = Vec::new();
        for l in active.iter().filter(|l| l.parent.is_none()) {
            out.push((l.id.clone(), 0));
            for c in active.iter().filter(|c| c.parent.as_deref() == Some(&l.id)) {
                out.push((c.id.clone(), 1));
            }
        }
        out
    }

    /// The projection's invariants (`spec/nested-lists-plan.md`).
    fn assert_invariants(doc: &Doc) {
        let all = doc.all_lists();
        let by_id: HashMap<&str, &ListView> = all.iter().map(|l| (l.id.as_str(), l)).collect();
        for l in &all {
            if let Some(p) = &l.parent {
                assert_ne!(p, &l.id, "a list under itself");
                let parent = by_id.get(p.as_str()).expect("a list under a missing list");
                assert!(
                    parent.archived_at.is_none(),
                    "a list under an archived list"
                );
                assert!(parent.parent.is_none(), "depth 2");
            }
        }
        let shown = tree(doc);
        let active = doc.active_lists();
        assert_eq!(shown.len(), active.len(), "every active list exactly once");
        let ids: HashSet<&str> = shown.iter().map(|(id, _)| id.as_str()).collect();
        assert_eq!(ids.len(), active.len());
    }

    fn rows<'a>(r: &'a [(&'a str, Option<&'a str>, bool)]) -> Vec<Option<String>> {
        resolve_list_parents(r)
    }

    #[test]
    fn projection_named_cases() {
        let some = |s: &str| Some(s.to_string());
        // Plain nesting.
        assert_eq!(
            rows(&[("p", None, false), ("x", Some("p"), false)]),
            [None, some("p")]
        );
        // Dangling, self, Inbox.
        assert_eq!(rows(&[("x", Some("gone"), false)]), [None]);
        assert_eq!(rows(&[("x", Some("x"), false)]), [None]);
        assert_eq!(rows(&[("x", Some("inbox"), false)]), [None]);
        // Two- and three-list cycles: all top level.
        assert_eq!(
            rows(&[("x", Some("y"), false), ("y", Some("x"), false)]),
            [None, None]
        );
        assert_eq!(
            rows(&[
                ("x", Some("y"), false),
                ("y", Some("z"), false),
                ("z", Some("x"), false)
            ]),
            [None, None, None]
        );
        // Too deep: y under z, x at top level.
        assert_eq!(
            rows(&[
                ("x", Some("y"), false),
                ("y", Some("z"), false),
                ("z", None, false)
            ]),
            [None, some("z"), None]
        );
        // Archived parent: the child at top level; an archived child
        // keeps its parent (shown in the archived section).
        assert_eq!(
            rows(&[("p", None, true), ("x", Some("p"), false)]),
            [None, None]
        );
        assert_eq!(
            rows(&[("p", None, false), ("x", Some("p"), true)]),
            [None, some("p")]
        );
        // A parent whose own register dangles or names an archived list
        // is top level, so it still takes children.
        assert_eq!(
            rows(&[("p", Some("gone"), false), ("x", Some("p"), false)]),
            [None, some("p")]
        );
        assert_eq!(
            rows(&[
                ("a", None, true),
                ("p", Some("a"), false),
                ("x", Some("p"), false)
            ]),
            [None, None, some("p")]
        );
    }

    #[test]
    fn place_list_nests_unnests_and_orders_within_the_group() {
        let doc = Doc::new().unwrap();
        let p = doc.add_list("P").unwrap();
        let t = doc.add_list("T").unwrap();
        let a = doc.add_list("A").unwrap();
        let b = doc.add_list("B").unwrap();

        // A to the end of P's empty group: right after P.
        doc.place_list(&a, Some(&p), None).unwrap();
        assert_eq!(parent_of(&doc, &a), Some(p.clone()));
        // B to the end of P's group: after A.
        doc.place_list(&b, Some(&p), None).unwrap();
        assert_eq!(
            tree(&doc),
            [
                (p.clone(), 0),
                (a.clone(), 1),
                (b.clone(), 1),
                (t.clone(), 0)
            ]
        );
        // B above A inside the group.
        doc.place_list(&b, Some(&p), Some(&a)).unwrap();
        assert_eq!(
            tree(&doc),
            [
                (p.clone(), 0),
                (b.clone(), 1),
                (a.clone(), 1),
                (t.clone(), 0)
            ]
        );
        // A out of the group, to top level above T.
        doc.place_list(&a, None, Some(&t)).unwrap();
        assert_eq!(parent_of(&doc, &a), None);
        assert_eq!(
            tree(&doc),
            [
                (p.clone(), 0),
                (b.clone(), 1),
                (a.clone(), 0),
                (t.clone(), 0)
            ]
        );
        // Moving the parent leaves its child under it.
        doc.place_list(&p, None, None).unwrap();
        assert_eq!(
            tree(&doc),
            [
                (a.clone(), 0),
                (t.clone(), 0),
                (p.clone(), 0),
                (b.clone(), 1)
            ]
        );
        assert_invariants(&doc);
    }

    #[test]
    fn place_list_at_group_end_follows_scattered_children() {
        let doc = Doc::new().unwrap();
        let p = doc.add_list("P").unwrap();
        let c1 = doc.add_list("C1").unwrap();
        let t = doc.add_list("T").unwrap();
        let c2 = doc.add_list("C2").unwrap();
        let x = doc.add_list("X").unwrap();
        // Children whose rows sit apart in the flat order.
        poke_parent(&doc, &c1, Some(&p));
        poke_parent(&doc, &c2, Some(&p));
        doc.place_list(&x, Some(&p), None).unwrap();
        let kids: Vec<String> = doc
            .active_lists()
            .into_iter()
            .filter(|l| l.parent.as_deref() == Some(&p))
            .map(|l| l.id)
            .collect();
        assert_eq!(kids, [c1, c2, x]);
        assert_eq!(tree(&doc)[4], (t, 0));
    }

    #[test]
    fn place_list_refusals() {
        let doc = Doc::new().unwrap();
        let p = doc.add_list("P").unwrap();
        let c = doc.add_list("C").unwrap();
        let x = doc.add_list("X").unwrap();
        let old = doc.add_list("Old").unwrap();
        doc.place_list(&c, Some(&p), None).unwrap();
        doc.set_list_archived(&old, true).unwrap();
        let bad = |r: Result<(), DocError>| assert!(r.is_err());
        bad(doc.place_list(&x, Some(LIST_INBOX), None));
        bad(doc.place_list(&x, Some(&x), None));
        bad(doc.place_list(&x, Some("gone"), None));
        bad(doc.place_list(&x, Some(&old), None));
        // A list with a parent can't take children.
        bad(doc.place_list(&x, Some(&c), None));
        // A list with children can't nest.
        bad(doc.place_list(&p, Some(&x), None));
        // `before` must be in the destination group.
        bad(doc.place_list(&x, Some(&p), Some(&x)));
        bad(doc.place_list(&x, None, Some(&c)));
        bad(doc.place_list(&old, None, None));
        bad(doc.place_list(LIST_INBOX, None, None));
        // A list with children can still move at top level.
        doc.place_list(&p, None, None).unwrap();
        assert_invariants(&doc);
    }

    #[test]
    fn place_list_is_one_undo_step_and_a_no_op_in_place() {
        let doc = Doc::new().unwrap();
        let p = doc.add_list("P").unwrap();
        let t = doc.add_list("T").unwrap();
        let x = doc.add_list("X").unwrap();
        doc.drain_events();
        let before = doc.oplog_vv();
        // Already at top level's end.
        doc.place_list(&x, None, None).unwrap();
        assert_eq!(doc.oplog_vv(), before, "no commit");
        assert!(doc.drain_events().is_empty());

        doc.place_list(&x, Some(&p), None).unwrap();
        let evs = doc.drain_events();
        assert!(evs.iter().any(|e| matches!(e,
            AppEvent::ListParentChanged { id, parent: Some(q) } if id == &x && q == &p)));
        assert!(
            evs.iter()
                .any(|e| matches!(e, AppEvent::ListMoved { id, .. } if id == &x))
        );
        assert!(doc.undo().unwrap());
        assert_eq!(parent_of(&doc, &x), None);
        assert_eq!(tree(&doc), [(p.clone(), 0), (t.clone(), 0), (x.clone(), 0)]);
    }

    #[test]
    fn delete_parent_promotes_children_in_one_undo_step() {
        let doc = Doc::new().unwrap();
        let p = doc.add_list("P").unwrap();
        let a = doc.add_list("A").unwrap();
        let b = doc.add_list("B").unwrap();
        doc.place_list(&a, Some(&p), None).unwrap();
        doc.place_list(&b, Some(&p), None).unwrap();
        doc.drain_events();
        doc.delete_list(&p, DeleteListMode::ToInbox).unwrap();
        let evs = doc.drain_events();
        for id in [&a, &b] {
            assert!(evs.iter().any(|e| matches!(e,
                AppEvent::ListParentChanged { id: i, parent: None } if i == id)));
            let (_, map) = doc.find_list(id).unwrap();
            assert_eq!(read_string(&map, KEY_PARENT), None, "register deleted");
        }
        assert!(doc.undo().unwrap());
        assert_eq!(parent_of(&doc, &a), Some(p.clone()));
        assert_eq!(parent_of(&doc, &b), Some(p.clone()));
    }

    #[test]
    fn archived_parent_drops_children_to_top_level_until_unarchived() {
        let doc = Doc::new().unwrap();
        let p = doc.add_list("P").unwrap();
        let a = doc.add_list("A").unwrap();
        doc.place_list(&a, Some(&p), None).unwrap();
        doc.drain_events();
        doc.set_list_archived(&p, true).unwrap();
        let evs = doc.drain_events();
        assert!(
            matches!(&evs[0], AppEvent::ListArchivedChanged { id, archived_at: Some(_) } if id == &p)
        );
        assert!(evs.iter().any(|e| matches!(e,
            AppEvent::ListParentChanged { id, parent: None } if id == &a)));
        assert_eq!(tree(&doc), [(a.clone(), 0)]);
        assert_invariants(&doc);
        doc.set_list_archived(&p, false).unwrap();
        assert_eq!(tree(&doc), [(p.clone(), 0), (a.clone(), 1)]);
    }

    #[test]
    fn archived_child_returns_under_its_parent() {
        let doc = Doc::new().unwrap();
        let p = doc.add_list("P").unwrap();
        let a = doc.add_list("A").unwrap();
        doc.place_list(&a, Some(&p), None).unwrap();
        doc.set_list_archived(&a, true).unwrap();
        assert_eq!(tree(&doc), [(p.clone(), 0)]);
        doc.set_list_archived(&a, false).unwrap();
        assert_eq!(tree(&doc), [(p, 0), (a, 1)]);
    }

    #[test]
    fn duplicate_rows_read_the_first_rows_parent() {
        let doc = Doc::new().unwrap();
        let p = doc.add_list("P").unwrap();
        let x = doc.add_list("X").unwrap();
        // A later row for X naming P: hidden, so ignored.
        let lists = doc.lists();
        let dup = lists.push_container(LoroMap::new()).unwrap();
        dup.insert(KEY_ID, x.as_str()).unwrap();
        dup.insert(KEY_NAME, "X again").unwrap();
        dup.insert(KEY_CREATED_AT, 1i64).unwrap();
        dup.insert(KEY_PARENT, p.as_str()).unwrap();
        doc.inner.commit();
        assert_eq!(parent_of(&doc, &x), None);
        // A later row for P doesn't make P a missing or second parent.
        let dup = lists.push_container(LoroMap::new()).unwrap();
        dup.insert(KEY_ID, p.as_str()).unwrap();
        dup.insert(KEY_NAME, "P again").unwrap();
        dup.insert(KEY_CREATED_AT, 1i64).unwrap();
        dup.insert(KEY_ARCHIVED_AT, 1i64).unwrap();
        doc.inner.commit();
        doc.place_list(&x, Some(&p), None).unwrap();
        assert_eq!(parent_of(&doc, &x), Some(p));
        assert_invariants(&doc);
    }

    #[test]
    fn concurrent_delete_of_parent_and_move_under_it() {
        let mut a = Doc::new_with_peer(1).unwrap();
        let p = a.add_list("P").unwrap();
        let x = a.add_list("X").unwrap();
        let mut b = Doc::new_with_peer(2).unwrap();
        sync(&mut a, &mut b);
        a.place_list(&x, Some(&p), None).unwrap();
        b.delete_list(&p, DeleteListMode::ToInbox).unwrap();
        sync(&mut a, &mut b);
        for d in [&a, &b] {
            assert_eq!(tree(d), [(x.clone(), 0)], "X kept, at top level");
            assert_invariants(d);
        }
        assert_eq!(a.fingerprint(), b.fingerprint());
    }

    #[test]
    fn concurrent_reparent_to_depth_two() {
        let mut a = Doc::new_with_peer(1).unwrap();
        let x = a.add_list("X").unwrap();
        let y = a.add_list("Y").unwrap();
        let z = a.add_list("Z").unwrap();
        let mut b = Doc::new_with_peer(2).unwrap();
        sync(&mut a, &mut b);
        a.place_list(&x, Some(&y), None).unwrap();
        b.place_list(&y, Some(&z), None).unwrap();
        sync(&mut a, &mut b);
        for d in [&a, &b] {
            assert_eq!(parent_of(d, &y), Some(z.clone()));
            assert_eq!(parent_of(d, &x), None);
            assert_invariants(d);
        }
        assert_eq!(a.fingerprint(), b.fingerprint());
    }

    #[test]
    fn concurrent_cycle_shows_both_at_top_level() {
        let mut a = Doc::new_with_peer(1).unwrap();
        let x = a.add_list("X").unwrap();
        let y = a.add_list("Y").unwrap();
        let mut b = Doc::new_with_peer(2).unwrap();
        sync(&mut a, &mut b);
        a.place_list(&x, Some(&y), None).unwrap();
        b.place_list(&y, Some(&x), None).unwrap();
        sync(&mut a, &mut b);
        for d in [&a, &b] {
            assert_eq!(parent_of(d, &x), None);
            assert_eq!(parent_of(d, &y), None);
            assert_invariants(d);
        }
    }

    #[test]
    fn remote_nesting_reaches_the_other_device_as_parent_events() {
        let dek = Dek::generate();
        let mut a = Doc::new_with_peer(1).unwrap();
        let p = a.add_list("P").unwrap();
        let x = a.add_list("X").unwrap();
        let mut b = Doc::new_with_peer(2).unwrap();
        b.apply_remote(&dek, &a.pending_export(&dek).unwrap().unwrap())
            .unwrap();
        a.mark_persisted();
        b.drain_events();
        a.place_list(&x, Some(&p), None).unwrap();
        b.apply_remote(&dek, &a.pending_export(&dek).unwrap().unwrap())
            .unwrap();
        let evs = b.drain_events();
        assert!(evs.iter().any(|e| matches!(e,
            AppEvent::ListParentChanged { id, parent: Some(q) } if id == &x && q == &p)));
        // And a remote archive of the parent drops the child in the event stream too.
        a.mark_persisted();
        a.set_list_archived(&p, true).unwrap();
        b.apply_remote(&dek, &a.pending_export(&dek).unwrap().unwrap())
            .unwrap();
        let evs = b.drain_events();
        assert!(evs.iter().any(|e| matches!(e,
            AppEvent::ListParentChanged { id, parent: None } if id == &x)));
    }

    #[test]
    fn snapshot_events_and_fingerprint_carry_nesting() {
        let doc = Doc::new().unwrap();
        let p = doc.add_list("P").unwrap();
        let x = doc.add_list("X").unwrap();
        let flat = doc.fingerprint();
        doc.place_list(&x, Some(&p), None).unwrap();
        assert_ne!(doc.fingerprint(), flat);
        let evs = doc.snapshot_events();
        assert!(evs.iter().any(|e| matches!(e,
            AppEvent::ListAdded { id, parent: Some(q), .. } if id == &x && q == &p)));
    }

    #[test]
    fn json_round_trip_keeps_nesting_and_maps_ids() {
        let src = Doc::new().unwrap();
        let p = src.add_list("P").unwrap();
        let x = src.add_list("X").unwrap();
        src.place_list(&x, Some(&p), None).unwrap();
        let mut export = src.export_json();
        // The child row before its parent: still nested on import.
        let lists = &mut export.lists;
        let xi = lists.iter().position(|l| l.id == x).unwrap();
        let row = lists.remove(xi);
        lists.insert(1, row);
        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();
        assert_eq!(parent_of(&dst, &x), Some(p.clone()));

        // Malformed ids: fresh ids minted, the parent follows the map.
        let mut export = src.export_json();
        for l in export.lists.iter_mut().filter(|l| !l.builtin) {
            l.id = format!("old-{}", l.name);
            if l.parent.is_some() {
                l.parent = Some("old-P".into());
            }
        }
        let dst = Doc::new().unwrap();
        dst.import_json(&export).unwrap();
        let all = dst.all_lists();
        let np = all.iter().find(|l| l.name == "P").unwrap();
        let nx = all.iter().find(|l| l.name == "X").unwrap();
        assert_eq!(nx.parent.as_deref(), Some(np.id.as_str()));
    }

    /// splitmix64: a seeded stream, so a failure names its seed.
    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
            let mut z = self.0;
            z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
            z ^ (z >> 31)
        }
        fn below(&mut self, n: usize) -> usize {
            (self.next() % n as u64) as usize
        }
        fn pick<'a, T>(&mut self, v: &'a [T]) -> Option<&'a T> {
            (!v.is_empty()).then(|| &v[self.below(v.len())])
        }
    }

    /// One random op on `doc`: create, delete, raw set / clear parent
    /// (past `place_list`'s refusals, as a concurrent state could hold),
    /// place, reorder, archive, unarchive.
    fn random_op(doc: &Doc, rng: &mut Rng) {
        let all: Vec<String> = doc.all_lists().into_iter().map(|l| l.id).collect();
        let any = |rng: &mut Rng| rng.pick(&all).cloned();
        match rng.below(9) {
            0 | 1 => {
                doc.add_list("L").unwrap();
            }
            2 => {
                if let Some(id) = any(rng) {
                    doc.delete_list(&id, DeleteListMode::ToInbox).unwrap();
                }
            }
            3 => {
                if let (Some(id), Some(p)) = (any(rng), any(rng)) {
                    poke_parent(doc, &id, Some(&p));
                }
            }
            4 => {
                if let Some(id) = any(rng) {
                    poke_parent(doc, &id, None);
                }
            }
            5 | 6 => {
                if let Some(id) = any(rng) {
                    let parent = any(rng).filter(|_| rng.below(2) == 0);
                    let before = any(rng).filter(|_| rng.below(2) == 0);
                    // Refusals are expected; only a refusal may fail.
                    let _ = doc.place_list(&id, parent.as_deref(), before.as_deref());
                }
            }
            7 => {
                if let Some(id) = any(rng) {
                    let i = rng.below(all.len());
                    let _ = doc.move_list(&id, i);
                }
            }
            _ => {
                if let Some(id) = any(rng) {
                    let archived = rng.below(2) == 0;
                    doc.set_list_archived(&id, archived).unwrap();
                }
            }
        }
    }

    #[test]
    fn invariants_hold_across_random_concurrent_peers() {
        const PEERS: usize = 3;
        // Seeds that end with a nested list, so the test can't pass on
        // flat trees alone.
        let mut nested = 0;
        for seed in 0..60u64 {
            let mut rng = Rng(seed);
            let mut docs: Vec<Doc> = (0..PEERS)
                .map(|i| Doc::new_with_peer(100 + i as u64).unwrap())
                .collect();
            for _ in 0..4 {
                docs[0].add_list("Seed").unwrap();
            }
            for _ in 0..40 {
                let i = rng.below(PEERS);
                random_op(&docs[i], &mut rng);
                // A partial merge: one peer pulls from another.
                if rng.below(3) == 0 {
                    let (to, from) = (rng.below(PEERS), rng.below(PEERS));
                    if to != from {
                        let bytes = docs[from]
                            .export_updates_after(&docs[to].oplog_vv())
                            .unwrap();
                        if !bytes.is_empty() {
                            docs[to].import_oplog_updates(&bytes).unwrap();
                        }
                    }
                }
                for d in &docs {
                    assert_invariants(d);
                }
            }
            // Full merge in a random order: every peer the same tree.
            for _ in 0..2 {
                for _ in 0..PEERS * PEERS {
                    let (to, from) = (rng.below(PEERS), rng.below(PEERS));
                    if to != from {
                        let bytes = docs[from]
                            .export_updates_after(&docs[to].oplog_vv())
                            .unwrap();
                        if !bytes.is_empty() {
                            docs[to].import_oplog_updates(&bytes).unwrap();
                        }
                    }
                }
            }
            for to in 0..PEERS {
                for from in 0..PEERS {
                    if to != from {
                        let bytes = docs[from]
                            .export_updates_after(&docs[to].oplog_vv())
                            .unwrap();
                        if !bytes.is_empty() {
                            docs[to].import_oplog_updates(&bytes).unwrap();
                        }
                    }
                }
            }
            let want = tree(&docs[0]);
            for d in &docs {
                assert_invariants(d);
                assert_eq!(tree(d), want, "seed {seed}: replicas disagree");
                assert_eq!(d.fingerprint(), docs[0].fingerprint(), "seed {seed}");
            }
            if want.iter().any(|(_, depth)| *depth == 1) {
                nested += 1;
            }
        }
        assert!(nested >= 10, "only {nested} seeds ended nested");
    }
}
