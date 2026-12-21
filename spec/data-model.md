# Data Model

## Loro doc layout

One Loro doc per account. **Schema version 4** — see "Schema versioning &
compatibility" below; v4 docs must never sync with v1/v2/v3 clients.

- `doc.get_map("items")` — `LoroMap<ItemId, LoroMap>`: item identity and
  content. Keyed by the item's stable UUID; each value is a child `LoroMap`
  (one Item, below). Items live here for their whole lifetime regardless of
  which list they're in or whether they're done/binned.
- `doc.get_movable_list("lists")` — `LoroMovableList<LoroMap>` where each map
  is one ListMeta. Unchanged from v1.
- `doc.get_map("settings")` — `LoroMap` for account-wide synced workspace
  settings. Unchanged from v1.
- `doc.get_movable_list("order/<list-id>")` — one **order container** per
  logical list. Inbox has none: it is a queue (`spec/inbox-plan.md`, built
  2026-11-16), and an old doc's `order/inbox` is dead history nothing reads. Entries are **encoded
  scalar strings only** (OrderEntry, below) — never child containers. The
  order container carries ordering; the `items` map carries everything else.
- `doc.get_movable_list("focus")` — the reserved **focus container**: a curated
  list-by-reference of **encoded scalar FocusRef strings only** (never child
  containers). Its own element order *is* the Focus order. Additive within v2 —
  a focus-unaware client simply never projects it. See `spec/focus.md`.
- `doc.get_map("place_alerts")` — in Home only: the items the account asked
  to be alerted at when near their place, item id → `true` (the key deleted
  when off), for items of any doc. Additive like `focus`. See
  `spec/place-alerts.md`.
- `doc.get_map("files")` — the **attachments** of items (built 2026-11-24):
  `LoroMap<FileId, entry>`, each entry one atomic plain map that names its
  owner item and holds the file's name, size and key. Additive within v4. See
  `spec/attachments.md`.

There is **no document-wide item MovableList**. Reordering one list mutates
only that list's order container.

Historical `columns/<list-id>` containers may exist in old accounts (custom
board columns, removed). They are unreachable history: v2 code never opens
them and never projects them.

## Item

One child `LoroMap` under `items`, keyed by `ItemId`.

| Field | Type | Notes |
|---|---|---|
| `id` | string | same as the map key; kept inside the map so a container handle resolves back to its id during diff translation |
| `text` | string | the user's content, trimmed. **May be empty** (2026-12-09): an untitled item, which `add_item*`, `edit_item_text` and import all accept, and which every client shows as "Untitled" (a display fallback, never written). The web and the Mac create one (a capture given a date, a place, a subtask or, on the web, a note, and no title: `notes-plan.md` "Web UI"), the Mac through the typed api's `capture`, which takes blank text; the CLI and the typed api's `add_items` still refuse it, and the iOS capture offers no field until it has a title. Stays a string register on purpose: a title is rewritten whole, so concurrent rewrites resolve by LWW to one clean title rather than a character interleaving (`notes-plan.md` "Why `text` stays a register") |
| `notes` | `LoroText` | optional free-form text, **Markdown** since 2026-12-22 (`notes-plan.md` §4; to the core it is plain text), as a **mergeable child text container** (`LoroMap::ensure_mergeable_text`, `notes-plan.md`). Absent until the first write; created lazily by whichever device writes first, and concurrent first writes on two devices merge into one container. Edits are applied as character diffs (`LoroText::update`), so concurrent edits from two devices merge character-wise. Clearing deletes the content and **keeps the key**: the key is never deleted, because a later `ensure` would resurface the hidden child's old content. Reads take the container's plain string; a stray string value at the key (a v3 leftover) is not read. |
| `location` | string? | **atomic placement register** — encoded `"<list_id>:<placement_id>"`, see below. **Absent for an item in Inbox**: Inbox is the absence of a list (`spec/inbox-plan.md`), so a move into it deletes the key and a capture into it writes none. An `inbox:<placement>` value from an older doc reads the same. |
| `lifecycle` | value | **atomic workflow register** — a plain `LoroValue` list `[state, at]` or `[state, at, from_state]`: the current workflow state (integer `0..=5`, see "Lifecycle"), the unix millis it was entered, and, on a closed item, the open lane it was closed from (2026-12-07, see "Lifecycle"). Absent ≡ `[Backlog, created_at]`; new items omit it. |
| `inbox_at` | i64? | unix millis the item last **deliberately arrived** in Inbox (a move in, a cross-doc move into Inbox, `delete_list`); never written by capture, lifecycle changes or a move out. Absent ≡ `created_at`. Inbox's queue key, ignored while the item is elsewhere. Plain LWW register (`spec/inbox-plan.md`). |
| `binned_at` | i64? | **bin mask** — unix millis when the item was binned. Present ≡ binned (masking the workflow state); absent ≡ not binned. Restore deletes the key, revealing the preserved workflow state. Orthogonal to `lifecycle`. |
| `when` | string? | optional **planned date**, shape-discriminated: `YYYY-MM-DD` (all-day, 10 chars) or `YYYY-MM-DDTHH:MM` (timed, 16 chars, `HH` 00–23, `MM` 00–59). No seconds. Floating wall-clock by default; a timed value may carry an RFC 9557 `[Zone]` suffix with an IANA id (`2026-07-13T14:00[Europe/London]`, 2026-11-23), which fixes it to one instant. Views never see the suffix: the core hands them the value as wall time in the device's zone, in the 16-char shape, with the zone beside it (`calendar-plan.md` "Fixed instants"). Absent ≡ unset; clearing deletes the key. One register so date and time cannot tear under concurrent edit; sorts by plain string compare (all-day leads its day). Means "happens on" or "act on". Fixed: never rewritten or rolled over by the clock, and never red past its day. A past `when` has gone by like an event: there is no "slipped" state (decided 2026-09-30, `calendar-plan.md`). See `calendar-plan.md`. A date-only `deadline` register sat beside it until 2026-11-24, when deadlines were removed: nothing reads or writes the key, and one written by an older build stays in the doc, ignored. |
| `when_suggested` | string? | optional **pending date suggestion** (2026-11-13), `when`-shaped and validated the same. A date a client read out of the title as it was typed, resolved at that moment and held until the user answers: yes moves it into `when` (`accept_item_when_suggestion`, one commit), no deletes the key, so a declined suggestion leaves nothing behind. Never a plan by itself: the web shows it only in the task surface, on an open item with no `when`. `set_item_when(Some)` deletes it in the same commit. Independent of `when` at the register level, so a concurrent suggestion beside a set `when` is harmless and ignored. See `spec/calendar-plan.md`, "Typed date phrases". |
| `event` | bool? | optional **event flag** (2026-11-16, `events-plan.md`): `true` says the `when` is when the item happens, not when to do it, so a passed `when` has gone by instead of being overdue. Effective only beside a `when` (`is_event` needs both; a flag left without a date by concurrent edits is inert). A dated item whose `duration` takes it past one day is an event without the flag (2026-11-25, derived on read; `events-plan.md` "Multi-day is an event"). Where the item shows, `location`, lifecycle and every other register are untouched. Absent ≡ not an event; clearing deletes the key, and `set_item_when(None)` deletes it in the same commit. |
| `duration` | i64? | optional **length in whole minutes**, `1..=525600` (one year of days). A length rather than an end so that moving `when` on one device and setting the length on another can never produce an item that ends before it starts; the end is derived (`when` + `duration`). Read by the shape of `when`: minutes from a timed start, whole days (`ceil(minutes / 1440)`, the last day being that many minus one past the start) beside an all-day one, ignored beside an absent one; the register is never cross-checked against `when` (no invalid state under concurrent edit). Absent ≡ unset; clearing deletes the key. Written by `set_item_when` too: a timed `when` on an item with no duration defaults it to 60 minutes in the same commit, and clearing `when` deletes it; timed → all-day keeps it. Out-of-range values read as unset. See `calendar-plan.md`. |
| `place` | value? | optional **atomic place register** — a plain `LoroValue` map `{label, lat?, lon?, address?, ref?}` set whole (the `lifecycle` pattern as a map), so a label and its coordinates can never be torn apart by concurrent edits. `label` is required (trimmed, 1..=200 chars); `lat` / `lon` are WGS84 decimal degrees and come as a pair or not at all; `address` is display-only; `ref` is an opaque provider hint. Absent ≡ unset; clearing deletes the key. Canonicalised and validated by `set_item_place`; a malformed value from another writer reads as unset. Shared by events ("where it happens") and tasks ("where it can be done"). See `place-plan.md`. |
| `created_at` | i64 | unix millis (client clock) |
| `created_by` | string? | optional **attribution**: the account id of whoever created the item. Written at creation iff the writing `Doc` has an author (`Doc::set_author`, set once at boot by hosts that know their account: the web client from the session, the CLI from the profile; anonymous and local-only writers set none). Never rewritten: edits, moves and lifecycle changes leave it alone, and a cross-doc move carries it; a JSON import counts as creation, so it stamps the importer's id (none without an author) and drops the exported value. Absent ≡ unattributed (pre-register items, anonymous writers). Rendered as an avatar in the item dialog's creation line on **shared docs only** (`sharing-plan.md` §Attribution). |
| `assignee` | string? | optional **assignment** (2026-11-17, `sharing-plan.md` "Assignment"): the account id of the one member the item is assigned to. A plain LWW string register, so two members assigning at once resolve to one of them. Absent ≡ unassigned; clearing deletes the key. `set_item_assignee` trims and rejects an empty id or one over 128 bytes, and is a no-op (no commit) when the value is already held. Self-asserted and unchecked like `created_by`: the core has no member list, so an id that is no longer a member stays as written and clients render it as a former member. Carried by duplicate and by export / import (an import into the personal workspace drops it, `Doc::set_personal`); a cross-doc move keeps it only when the assignee is the mover (`adopt_items`). |
| `subtasks` | mergeable `LoroMovableList`? | optional **subtasks** (2026-11-18, `subtasks.md`): text nodes with done / not done, in their own order. A mergeable child of the item map (as `notes`), absent until the first subtask is added, so two devices adding an item's first subtask offline merge into one list. Each element is one atomic plain map `{id, text, done?}` (the `place` pattern): `id` is a uuid unique within the parent and stable across renames, ticks and moves; `text` is trimmed, non-empty, at most 500 chars; `done` is written only when true. Concurrent writes to different subtasks all land; concurrent writes to the same one (a tick against a rename) are last-writer-wins on the whole node. At most 200 per item. A malformed node, or a repeated id, stays in the list unread. Not items: no location, lifecycle, dates or search entry. Each of `add_subtask` / `set_subtask_text` / `set_subtask_done` / `move_subtask` / `remove_subtask` is one commit and one workspace undo step, a no-op (no commit) when nothing changes, and emits `ItemSubtasksChanged` with the whole list. `add_subtask` takes `done`, so a subtask added already ticked (2026-12-09) is still one commit. Carried by duplicate, export / import and a cross-doc move, and part of the fingerprint. |
| `started_at` | i64? | **reflection stamp**: set (write-once) the first time the item enters In Progress; never cleared. Feeds analytics (created → started); no view reads it. |
| `done_at` | i64? | **reflection stamp**: set each time the item enters Done; never cleared, so it survives later binning and un-doing. Feeds analytics (started → done); view sorts use the register's `at`, not this. |

Item type is implicit (currently always text). Add an `item_type` field when
other kinds appear. Events are deliberately not a kind: an event is an
ordinary item with a `when` and the `event` flag (`events-plan.md`).

### Lifecycle

Lifecycle is a **workflow register plus a bin mask** — two persisted fields:

```
enum WorkflowState {          // the `lifecycle` register, 0..=5
    Backlog    = 0,
    Todo       = 1,
    InProgress = 2,
    Review     = 3,
    Done       = 4,           // closed: completed
    Cancelled  = 5,           // closed: deliberately dropped, not completed
}

enum ItemLifecycle {          // API-level resolved lifecycle
    Backlog, Todo, InProgress, Review, Done, Cancelled,
    Binned,                   // = binned_at present, masking the state
}
```

The first four states are **Open**; Done and Cancelled are the two
**closed** (terminal) states. Cancelled exists because "I decided not to do
this" is a real outcome worth keeping next to what was finished — unlike
the bin, which is for mis-captures and duplicates that may be hard-deleted.
It is not a completion: it never writes `done_at`, and it renders as a cross
where Done renders a tick. Cancelled is **not** a board lane; cancelled items
share the Done lane and the Done view (`spec/board.md`).

The `lifecycle` field is a single **atomic register** holding a plain
`LoroValue` list `[state, at]` — the current workflow state and the
unix-millis time it was entered. A plain value (unlike a child container) is
written in one op and merged whole by last-writer-wins, so the state and its
timestamp can never be torn apart by concurrent edits — the same atomicity
rationale as `location`, without the string encoding (Loro value lists don't
need one).

A closed item's register may carry a third member, `from_state`
(2026-12-07): the open lane the item was in when it was closed, so that
un-done puts it back there instead of in Backlog. It is written by the Done
and Cancelled transitions, in the same value as the state, and only when the
lane left is Todo, In Progress or Review: Backlog is where un-done lands
anyway, so a register closed from Backlog stays `[state, at]`. A closed item
changing closed state (Done to Cancelled or back) keeps the one it has; any
write of an open state drops it. It is current state, not history: nothing
reads the oplog for it, so it survives a trim and reads the same on every
device. `ItemView.from_state` exposes it, the fingerprint hashes it, and the
JSON export carries it as `lifecycle.fromState`.

**Bin is not a workflow state.** `binned_at` is an independent optional
register: present ≡ binned, and it *masks* whatever the workflow register
holds. Restore deletes the key and the preserved workflow state (which may be
Done) is revealed — for free, since the register was never touched. This is
the one piece of masking kept from the old design; the workflow ladder itself
has none.

Reading:

- Register **absent** ⇒ `[Backlog, created_at]`. New items omit both fields.
- Register **unparseable** — wrong shape, non-integer members, or an
  unrecognized `state` (e.g. written by a newer client) ⇒ the same fallback. A
  future state degrades to Backlog: visible and open, never silently hidden.
- Resolved lifecycle = `Binned` when `binned_at` is present, else the
  register's state.
- A list of any length but two or three is unparseable. A `from_state` that
  is not an integer, not a known state, or not Todo / In Progress / Review,
  or one beside an open state, reads as **absent** and leaves the state and
  timestamp standing: an item closed by a newer client stays closed here.

Projections:

- **Open** = `binned_at == null && state <= Review` (Backlog | Todo |
  In Progress | Review). The four open states share the list's single manual
  order — the state partitions Open into board lanes without reordering
  anything (`spec/board.md`).
- **Done view** = `binned_at == null && state is Done | Cancelled` (closed,
  not binned), sorted by the register's `at` desc (id asc tiebreak).
  Cancelled rows render muted with a cross; clients may offer a display-only
  "hide cancelled" filter.
- **Bin view** = `binned_at != null`, sorted by `binned_at` desc.

`ItemView::lifecycle()` returns the resolved `ItemLifecycle`; `ItemView` also
exposes the register's `at` (as `lifecycle_at`) and `binned_at` for the
timestamp sorts and display.

**Concurrency.** Two independent LWW registers, merged per-field, resolved by
one precedence rule (binned mask wins while present) — deterministic on every
replica. Within the workflow ladder there is no masking at all: concurrent
transitions converge to the later whole-value write, and **un-done is itself
a plain write** of the lane named by the register it reads (`from_state`,
Backlog when there is none) rather than an unmasking. A concurrent
bin-vs-transition pair converges to both: the item is binned, with the other
device's state preserved underneath for restore. Restore *position* is also
exact: lifecycle writes never touch order containers (see below), so a
restored item reappears at its old place in the list order.

Binned and Done items keep their `location` (and therefore their logical
list membership) so "restore to original list" works. Hard delete (e.g.
emptying the bin) removes the key from the `items` map — Loro handles the
tombstone — and best-effort removes the item's order entries.

**Reflection stamps.** Two plain optional registers ride along with transitions
(written in the same commit) purely for the analytics/table direction:
`started_at` (first entry into In Progress, write-once) and `done_at` (last
entry into Done, never cleared). They are not part of state resolution and no
view sorts on them; a rolling `[state, at]` register alone would forget every
transition but the last, which is exactly the history the reflection lens
needs. Delete this pair (and the two write lines) to drop the feature.

## Location and placement IDs

```
Location   = "<list_id>:<placement_id>"     (value of item.location)
OrderEntry = "<item_id>:<placement_id>"     (element of order/<list_id>)
FocusRef   = "<item_id>"                     (element of focus; local doc)
           = "<doc_id>:<item_id>"            (future: cross-doc — see spec/focus.md)
```

All three are single **encoded scalar strings**. Rationale (vs a structured
`LoroValue::Map`): a scalar register is written in one op, so `list_id` and
`placement_id` can never be torn apart by concurrent edits — there are no
independently-mergeable sub-fields to conflict. It is also smaller on the wire
and trivially comparable. The separator `:` is reserved: ids are uuid-v7 hex
(`[0-9a-f]{32}`) or the literal `inbox`, so it can
never appear inside a component. Parsing splits on the **first** `:`. (A bare `FocusRef` has no `:` and
is a local-doc item id; the emitter writes only this form today — see
`spec/focus.md`.)

A `placement_id` is a fresh uuid-v7 generated whenever an item is *placed*
into a list (add, cross-list move, delete-list reassignment). It is **not**
regenerated by within-list reorders, lifecycle changes, or content edits.

### Why placement IDs are required

A cross-list move is a delete-plus-insert across two order containers plus a
`location` register write. Two devices concurrently moving the same item to
different lists each insert an entry into a different container; the CRDT
keeps both inserts. The item's `location` register resolves the conflict
(last-writer-wins on the whole atomic value); the losing insert becomes a
**stale entry**. An order entry is *visible* only when it matches the item's
winning location:

```
visible(entry in order/L) :=
       items[entry.item_id] exists
    && items[entry.item_id].location.list_id == L
    && items[entry.item_id].location.placement_id == entry.placement_id
    && no earlier visible entry in order/L has the same item_id
```

Stale and duplicate entries are therefore harmless garbage: they can never
make an item visible (wrong placement), never duplicate a visible item (first
match wins), and can be cleaned opportunistically (see Reconciliation).

## Projection invariants

- **Item location is authoritative.** The `items` map + `location` register
  fully determine which list every item belongs to. Order containers only
  order; they never own membership.
- **Stale order entries never make an item visible.** (Visibility rule
  above.)
- **Duplicate entries produce one visible item.** First visible match in
  container order wins; later duplicates are ignored.
- **Duplicate ListMeta rows produce one visible list.** `lists` is a
  sequence, not a map, so two rows can carry the same `id` (two peers
  importing the same JSON file while both offline, or a direct Loro writer).
  The first row in container order is the list — the same row every id-keyed
  mutator (`rename_list`, `set_list_archived`, `move_list`, …) reaches — and
  later rows are hidden by `all_lists` and ignored when resolving a reorder
  target. Items are a map keyed by id, so the same race collapses to one item
  plus a stale order entry.
- **Missing canonical entries never hide data.** An item whose `location`
  names list `L`/placement `p` but has no matching entry in `order/L` (lost
  to concurrent deletion, partial history, or bugs) is still projected: it is
  appended after all entry-backed items of `L`, in `(created_at, id)`
  ascending order — deterministic across replicas. This is the **fallback
  tail**.
- **Inbox is a queue** (`spec/inbox-plan.md`). It has no order container, so
  every item in it sorts as "tail", by `(inbox_at ?? created_at, created_at,
  id)` ascending. An item is in Inbox when its `location` is missing (what
  Inbox writes), names `inbox` (older docs), is unparseable, or names a list id with no ListMeta row (an
  *orphan*, left by a concurrent move into a list another device deleted);
  views report an orphan's `list_id` as `inbox`. A reorder within Inbox is
  refused (`Invalid`); a move into it ignores the requested index.
- **Reads never mutate.** Projection (including the fallback tail) is pure;
  it never writes order entries. Materializing fallback placements into real
  entries happens only through the explicit reconciliation mutation.
- The Done view (closed items: Done and Cancelled) sorts by the workflow
  register's `at` desc (id asc tiebreak), the Bin view by `binned_at` desc;
  both are timestamp sorts, not order-container projections.

### Resolved order

The **resolved order** of list `L` = visible entries of `order/L` in
container order, then the fallback tail. It covers items of *all* lifecycle
states that locate to `L`. The **Open** projection of `L` is the resolved
order filtered to open items (`state <= Review && binned_at == null`). The
four open states share this single order — the workflow state partitions Open
into board lanes without reordering. The
resolved order — not just the Open projection — is part of logical state (it
fixes restore positions), so `doc_fingerprint` hashes it. The **Focus order** is
logical state too (it fixes the curated Focus sequence), so `doc_fingerprint`
hashes the focus container's order as well (`spec/focus.md`).

## Done / binned items stay in the order container

**Decision:** lifecycle writes (the workflow register and the `binned_at`
mask) do **not** touch order containers. A hidden item's entry stays where it
is; restore simply makes the item visible again in exactly its former
position.

Tradeoffs considered:

- *Keep entries (chosen)*: restore is deterministic and exact for free; done/
  bin toggles are single map writes (cheap, clean undo steps, no concurrent
  order churn). Cost: an order container's length grows with the list's
  *lifetime* item count, so projecting a list is O(lifetime items in that
  list). At the 13k-lifetime-items yardstick this matches today's cost for
  `inbox` while making every *other* list's projection proportional to its own
  history — hard delete (bin emptying) prunes binned entries, and the explicit
  aged sweep (`reconcile_with`, "Reconciliation" below) prunes the rest after a
  grace window.
- *Remove entries + restoration anchors (rejected)*: keeps order containers
  live-only (faster projection) but restore needs anchor bookkeeping that is
  itself concurrency-prone (anchor deleted/moved/hidden), turns every done/
  bin toggle into a two-container mutation, and makes undo of a lifecycle flip a
  structural edit. Complexity concentrated on the most common mutation in the
  product; rejected.

## Mutation contracts

Every mutation below forms **one Loro commit** (one undo step, one op group).

- **Add item** — create the item map in `items` (id, text, created_at,
  and created_by when the doc has an author),
  generate a placement id, set `location = target:placement` atomically,
  insert `"item:placement"` into `order/target` at the requested position.
- **Reorder within one list** — `MovableList::mov` on the list's order
  container. The placement id is preserved; `location` is untouched.
- **Move across lists** — generate a fresh placement id; set the new
  `location` atomically; insert the matching entry into the target order
  container; best-effort delete the old entry (and any other entries for
  this item) from the source order container. Concurrent moves converge via
  the location register; the loser's entry goes stale.
- **Set lifecycle** — every lifecycle transition is **one Loro commit** on the
  item map only (order containers are untouched — see decision above); the
  bulk variant shares one `now` across all items, and re-applying the current
  resolved state is a no-op (no commit, no event). The targets:

  | Target | `lifecycle` register | `binned_at` |
  |---|---|---|
  | Backlog / Todo / In Progress / Review / Done / Cancelled | write `[state, now]` | clear |
  | Binned | *untouched* (preserved for restore) | set now |

  Reflection stamps ride in the same commit: entering In Progress sets
  `started_at` iff absent; entering Done sets `done_at`. Entering Cancelled
  stamps nothing — it is not a completion, and throughput analytics must
  not count it as one; the register's own `at` is the cancelled time.

  The convenience transitions:

  - **Un-done** — set lifecycle to the register's `from_state`, the open
    lane the item was closed from, or Backlog when it names none (closed from
    Backlog, or closed before 2026-12-07). Still a plain register write: the
    lane comes from the value being replaced, not from history. Applies to
    both closed states: reopening a Cancelled item is the same write. A drop
    from Done into a named lane, or any other explicit open target, ignores
    `from_state`.
  - **Restore from Bin** — clear `binned_at` only, revealing the preserved
    workflow state (which may itself be Done or Cancelled, if the item was
    closed before it was binned).

  An item's order entry never moves on a lifecycle change; restore/un-done
  reveal it in its former position (or the fallback tail if its entry was
  lost). Board drops that additionally reorder within the shared Open order
  fold the `move_item` reorder into the *same* commit.

  **Focus exception (the one second-container write).** The **Done** and
  **Cancelled** transitions additionally remove the item's focus ref(s) from
  the `focus` container in the same commit, so closing an item removes it from
  Focus and it does not return on un-done. This is the sole lifecycle
  transition that touches a container other than the item map; it is
  justified because a closed focus ref renders nothing (the Focus view is
  Open-only) and Focus must stay finite without relying on the unwired
  `reconcile()`. Transitions between the four open states — including
  into Review — never touch Focus. **Binned does not** touch the focus
  container — binned refs are filtered from the view and swept on the next
  focus interaction. See `spec/focus.md` "Lifecycle interplay".
- **Hard delete** — delete the item's key from `items`; best-effort remove
  its entries from its located order container. Entries elsewhere are
  invisible anyway (item lookup fails) and left to reconciliation.
- **Delete list** `delete_list(list_id, mode)` — refuses for `inbox`.
  Every item located in the list (open, done *and* binned) is
  relocated to Inbox (its `location` deleted) with one shared `inbox_at = now`,
  so it lands at the end of the queue (ties by `created_at`; the list's manual
  order is lost). `ToInbox` (the default) leaves every lifecycle alone, so
  open items land open in Inbox and closed ones show in Done located in Inbox;
  `ToBin` also bins the open items, with the same `now`. Other
  registers and Starred refs are untouched. The ListMeta row is deleted in the
  same commit, so one undo restores the row and every register. The abandoned
  `order/<list-id>` container remains as unreachable history (root containers
  can't be deleted; it simply stops being projected).

### Reconciliation

`reconcile()` is an explicit, idempotent maintenance mutation (never run
implicitly by reads; today its only caller is `monoplan workspace reconcile`,
and it commits with origin `"sweep"`, excluded from undo — `sync-protocol.md`
"Commit origin tagging"): for every list it removes stale/duplicate entries and
appends real entries for **open** fallback-tail items (using each item's existing
placement id; closed tail items stay entry-less until they reopen), and it
deletes ListMeta rows that repeat an earlier row's id (keeping the first).

**Aged sweep (built 2026-11-03).** `reconcile_with(Some(cutoff))` additionally
removes the order entries of items that have been closed since before `cutoff`
— binned by `binned_at`, else Done / Cancelled by the workflow register's `at`.
This is the bound on the "order containers grow with lifetime" cost accepted
under "Done / binned items stay in the order container": entries stay for a
grace window (the CLI's `--keep-days`, default 30), long enough that restore
and un-done are exact where it matters, then go. After the sweep a reopened
item lands at the **fallback tail** (already the rule for a lost entry) and the
next structural pass gives it a real entry there. The sweep is deterministic
for a fixed cutoff, idempotent, and converges with a concurrent reopen on
another device (both end with the item open at the tail). Lifecycle writes
remain single-register writes; only the sweep touches order containers.

The projection index makes the swept state free: list membership is kept both
whole (`members`, walked only by the all-lifecycle resolved order) and as its
open subset (`open_members`), and the fast-path gate counts visible entries of
*open* items only. So a closed item without an entry is not an open-tail member
and never demotes its list to the full projection walk — which is why the sweep
removes entries rather than relocating items, and why it is not a data-model
change. It also prunes **focus** refs that are missing / closed / binned /
foreign and dedups them (`spec/focus.md`). One commit; a no-op when the doc is
clean. Clients may run it opportunistically (e.g. after bootstrap); nothing
depends on it running — Focus stays bounded via auto-remove-on-close and the
sweep folded into each focus mutation.

## ListMeta

| Field | Type | Notes |
|---|---|---|
| `id` | string | uuid v7 hex; stable, used in `Location.list_id` |
| `name` | string | display name |
| `icon` | string? | user-chosen display icon, one register: `svg:<name>` or `svg:<name>:<colour>`, a name from the curated set and a colour from `red` / `orange` / `yellow` / `green` / `blue` / `purple` (the `list_*` tokens, `spec/colors.md`). Absent / empty ≡ the default (`file`, no colour), which is never written: picking it clears the key. A value a client can't read (an emoji, written before 2026-12-21, or a name or colour it doesn't know) draws as the default. Decided 2026-12-21: 70 curated icons (Mage and MingCute; fence and indoor-rowing dropped and 16 added the same day, a list left on a dropped one draws as the default), a picker seven to a row under a row of seven swatches (plain, then the six colours); emoji dropped. Web built (`js/web/src/listIcons.ts`, `IconPicker.tsx`, `ListIcon.tsx`, not browser-checked); macOS the same day, compiled and not yet run in the app (the Kit's `ListIcon` / `ListIconArt`, the art generated from the web's set by `bun run gen:list-icons` and checked against it by `ListIconsTests`; `ListIconPicker.swift` from "Change Icon…" on a sidebar list's menu; `ListGlyph` wherever a list's icon is drawn); iOS the same day, compiled and not yet run on a device (the icons as template image sets in `Assets.xcassets/ListIcons`, written by the same script, checked by `ListIconsTests`; `ListGlyph` and the `ListIconPicker` sheet from "Choose Icon" in a list page's "..." menu, in `ListIconPicker.swift`; `EmojiKeyboard.swift` gone). |
| `view` | string? | the list's **saved default view** — an encoded scalar (`"list"` / `"board"` / `"board:<visible lanes>"`) written as one register so a concurrent save can't tear the mode apart from the lane set. Absent (or unparseable, e.g. written by a newer client) ≡ no saved default: clients fall back to their own. Clients may override it locally. See `spec/board.md`. |
| `archived_at` | i64? | unix millis when the list was archived. **Absent ≡ active; present ≡ archived.** Written by `set_list_archived`; unarchiving deletes the key. Archiving is pure ListMeta metadata — see "Archived lists" below. |
| `created_at` | i64 | unix millis |
| `parent` | string? | the id of another list in this doc the row is shown under in the sidebar, one level deep (`spec/nested-lists-plan.md`). Absent ≡ top level. Kept as written and read only through the projection (`resolve_list_parents`): `ListView.parent` is the **resolved** parent, `None` for a dangling, cyclic, archived or too-deep one. Written by `place_list` with the flat move in one commit; `delete_list` deletes it on the rows naming the deleted list in its own commit. Exports carry the resolved parent (`parent`, skipped when top level). |

### Archived lists

Archiving is the user-facing way to remove a list from the active workspace
without destroying anything. It is a single-register write on the ListMeta row
(`archived_at`), and **nothing else**:

- Item `location` registers, placements, and order containers are untouched.
- Item lifecycle, timestamps, notes, and planned dates are untouched.
- Focus refs are untouched.
- The list keeps its id, name, icon, saved view, `created_at`, and its position
  in the `lists` MovableList.

Unarchiving deletes the key and the list reappears in the active projection
exactly as it was.

**Open items at archive time.** Archiving never moves items: open items
stay open in the archived list (decided 2026-11-16, replacing the web's
2026-10-29 "Move N open items to Inbox?" checkbox). Moving them into Inbox
would make unarchive restore an empty list and refill Inbox with work that
was already sorted. If you want the items somewhere else, move them first,
or delete the list. Because archiving still hides that work from the
active nav, the web, iOS and macOS confirm first, and the web and macOS
skip the confirm for a list with no open items. On macOS, Archive is in a
sidebar list's right-click menu, and an archived list opened from search
has an Unarchive button in the toolbar (2026-12-21, compiled and not yet
run in the app). Every surface handles open items in
an archived list, whether they were there at archive time or landed later
from another device: search badges such hits "Archived", and Starred and
the archived board still show them. The bin is deliberately *not* used
here: it is the pre-delete staging area (`empty_bin` hard-deletes), and
routing shelved work through it would make a reversible archive one
`bin empty` away from loss. The CLI's `list archive` archives without
asking.

**Projections.** `all_lists()` remains the canonical projection: every ListMeta
row in CRDT order, archived or not — archived lists never disappear from it.
Clients derive two views from it: the **active** projection (`archived_at`
absent — the main nav, capture/move destinations, keyboard nav) and the
**archived** projection (`archived_at` present — the archived section).
Archived lists stay searchable, their boards stay intact, and items locating to
them keep rendering the list's name.

**`set_list_archived(list_id, archived)`** — refuses for the reserved `inbox`.
Archiving an active list writes `archived_at = now`; unarchiving deletes the
key. Re-applying the current state is a no-op: no commit, no event. One commit
otherwise; emits `ListArchivedChanged { id, archived_at }`. `ListAdded` also
carries `archived_at` so snapshot/backfill consumers materialize archived lists
correctly.

**Reordering.** Because clients render only active lists in their draggable
nav while the `lists` MovableList still holds archived rows in place, an
active-index drop target does not equal the raw CRDT index. `move_list` on an
**active** list therefore interprets `target_index` as a position within the
active-list projection and resolves it to the raw index itself (moving an
archived list — no client UI does today — keeps raw-index semantics). The
emitted `ListMoved.index` remains the list's position in the full `all_lists`
projection.

Archive and delete are both user-facing (`spec/inbox-plan.md`): archive
shelves a list intact and reversibly, delete drops the row and sends its items
to Inbox (or the Bin). Delete is not owner-only in a shared workspace; the
clients' dialogs say who will see the items.

Whether the nav shows an open-item count (all Open states) beside each list is a **device preference**, not doc state (web: the `listcounts` cookie, `listCounts.ts`; macOS: `UserDefaults`, `spec/mac-window-plan.md` "Settings"; off by default; iOS shows no per-list counts). It was the synced `WorkspaceSettings.show_list_counts` until 2026-11-13; a doc may still carry that key and nothing reads it. There is no per-list override; Inbox's count is always shown regardless.

## Built-in lists

Monoplan has one reserved list, the primary capture list.

- `inbox` — rendered as "Inbox". This id is reserved and addressable by items,
  but it is not stored as a `ListMeta` row in the `lists` MovableList. It is
  an arrival-ordered queue with no order container (`spec/inbox-plan.md`), and
  the catch-all for items whose list row is gone. Its label is client-defined (the localized
  built-in) and it is non-renamable, non-movable, and non-deletable — there is
  no display-name override. Doc-level settings for it live in `settings`.

There was a second, `events` (2026-10-02 to 2026-11-16), the home of
events. It is gone: an event is now a flag on the item (`event`,
`events-plan.md`). An item still located in `events` in an old doc is an
orphan and projects into Inbox; it is not read as an event.

Inbox's Open projection leaves out items that have a `when`
(`inbox-plan.md` "Membership"): `ItemView::is_listed` is `is_open`, minus
a dated item of Inbox. It is what list rows, counts and every
`open_index` are over. User lists show every open item.

The bin is *not* a list; it's the `binned_at` mask on items.

**Focus** is a reserved lens, not a list — the `focus` container of FocusRefs
(`spec/focus.md`), projected as a flat ordered view of Open referenced items. It
is non-renamable and non-deletable, and like the bin it is not a `ListMeta` row.

## WorkspaceSettings

Doc-level synced settings that are not owned by any specific `ListMeta`.

| Field | Type | Notes |
|---|---|---|
| `inbox_view` | string? | the reserved `inbox` list's **saved default view**. Inbox has no `ListMeta` row, so its `view` register lives here — same encoding, same absent ≡ no-default reading. See `spec/board.md`. |
| `doc_name` | string? | the doc's user-facing name (`spec/sharing-plan.md`), trimmed. Doc content — every member sees it, the server never does. Absent ≡ unnamed (clients fall back to a built-in label); the Home doc is never named, clients label it "Personal". |
| `calendar_hidden_docs` | list of string? | doc ids hidden from the merged calendar lens. A **personal** cross-doc preference: only ever read on the account's Home doc (which syncs across its devices and is never shared). Deduped; absent / empty ≡ every doc shown; the key is deleted once empty. Unknown ids are harmless. |

## Mutations (rust core API surface)

All mutations go through Loro APIs internally; the core exposes typed helpers:

- `add_item(list_id, text) -> ItemId`
- `duplicate_item(item_id) -> ItemId` — a new item in the same list carrying the original's text, notes, `when`, duration and place. An open original's copy keeps its workflow state and sits directly after it; a closed one's is a Backlog item appended to the list. Not copied: stamps, `when_suggested`, Starred references. Rejects a binned item with `Invalid`. Composed from the setters below: one commit per copied field.
- `move_item(item_id, target_list_id, target_index)` — in-list reorder when
  `target_list_id` equals the current list (order `mov`, placement kept);
  cross-list move otherwise (fresh placement, atomic location write,
  entry delete+insert). One commit either way.
- `set_item_lifecycle(item_id, lifecycle)` / `set_items_lifecycle(item_ids, lifecycle)` — move one or many items to an `ItemLifecycle` (`Backlog | Todo | InProgress | Review | Done | Cancelled | Binned`) in a single commit, writing the `[state, at]` register / `binned_at` mask (plus reflection stamps) per the transition table above. This is the primitive the board uses; the `done`/`bin`/`restore`/`un-done` helpers below are convenience wrappers over it.
- `edit_item_text(item_id, text)`
- `set_item_when(item_id, when)` — `Some(value)` validates `YYYY-MM-DD` or
  `YYYY-MM-DDTHH:MM` and writes the `when` register with the trimmed value;
  `None` deletes the key. One commit. Rejects anything else (seconds, offsets,
  the reserved zone suffix) with `Invalid`. Emits `ItemWhenChanged { id, when }`;
  `ItemAdded` carries `when` too. Export dumps carry `when` only when set.
- `set_item_when_suggested(item_id, when: Option<&str>)` writes or deletes
  the `when_suggested` register (same validation; a write that changes
  nothing makes no commit) and emits `ItemWhenSuggestedChanged { id,
  when_suggested }`. `accept_item_when_suggestion(item_id)` is the yes:
  `set_item_when` with the pending value, which clears the suggestion in
  the same commit; it returns `false` and touches nothing when none is
  pending. `ItemAdded`, the fingerprint and export dumps carry the
  register (dumps only when set).
- `set_item_duration(item_id, duration)` — `Some(minutes)` validates
  `1..=525600` and writes the `duration` register; `None` deletes the key. One
  commit. Emits `ItemDurationChanged { id, duration }`.
- `set_item_place(item_id, place)` — `Some(place)` canonicalises
  (`Place::normalized`: trimmed strings, empty optionals dropped, coordinates
  as a pair, bounds) and writes the `place` register as one plain map value;
  `None` deletes the key. One commit. Rejects a bad value with `Invalid`.
  Emits `ItemPlaceChanged { id, place }`; `ItemAdded` carries `place` too.
  Export dumps carry `place` only when set; import drops a malformed one.
- `add_list(name) -> ListId`
- `rename_list(list_id, name)`
- `set_list_archived(list_id, archived)` — archives (`true`) or unarchives
  (`false`) a user list; refuses for `inbox`. Metadata-only: performs **no**
  item, order, lifecycle, or Focus mutations. No-op (no commit, no event) when
  the list is already in the requested state. See "Archived lists" above.
- `set_doc_name(name)` — `Some(name)` (trimmed, non-empty) names the doc, `None` / blank un-names it (key deleted). One commit; a no-op when unchanged. Emits `SettingsChanged`.
- `set_calendar_doc_hidden(doc_id, hidden)` — the personal cross-doc preference (Home doc only; the core does not enforce which doc). One commit, a no-op when already in the requested state, and emits `SettingsChanged`. It rejects a blank id with `Invalid` and does not validate the id otherwise (the core holds no doc registry).
- `set_default_view(list_id, view)` — saves (`Some`) or clears (`None`) a list's default view as one encoded register; accepts the reserved `inbox`, whose value lands in `settings.inbox_view` and reports via `SettingsChanged` rather than `ListDefaultViewChanged`. One commit; a no-op when unchanged. See `spec/board.md`.
- `delete_list(list_id, mode)` — `mode` is `DeleteListMode::ToInbox` or `ToBin`; refuses for `inbox`; see "Delete list" contract above. Exposed by every client (`spec/inbox-plan.md`).
- `empty_bin()` — hard-deletes all `Binned` items.
- `delete_binned(item_id)` — hard-deletes one `Binned` item.
- `export_items(item_ids)` / `adopt_items(items, list_id, target_index)` /
  `release_items(item_ids)` — the halves of a cross-doc move
  (`spec/sharing-plan.md` "Cross-doc move"). `export_items` reads the items'
  export form; `adopt_items` inserts another doc's export as a block at
  `target_index` of the list's Open projection, ids preserved, not binned,
  one commit, rejecting an id already present; `release_items` removes
  items and their order entries whatever their lifecycle, one commit, as an
  ordinary undo step (the undo history is kept, unlike a hard delete).
  `move_items_across_docs(src, dst, …)` composes them with
  `retarget_focus` in the safe order (adopt, re-point, release).
- `add_to_focus(item_id, index)` / `remove_from_focus(item_id)` / `move_in_focus(item_id, index)` — curated Focus lens mutations over the `focus` container (`spec/focus.md`). Each is one commit and sweeps dead focus refs. `add_to_focus` no-ops when the item already has a visible ref.
- `focus_view()` / `focus_refs()` — the Focus projection (Open, deduped, resolved order). Pure reads.
- `reconcile()` — explicit stale/duplicate/missing order-entry repair plus focus
  ref pruning/dedup; see Reconciliation.

The wire format for updates is whatever Loro emits — opaque bytes from the server's POV.

## JSON export / import

`export_json()` is the **semantic portability dump**: settings, every list
(reserved rows flagged `builtin`), every item with its lifecycle register,
reflection stamps, `when` / `duration` / `place` / `created_by`
/ `assignee` / `subtasks` when set, and the Focus refs in order. It is not a CRDT backup — no Loro
history rides it — and its ids are the doc's real ids.

`import_json()` is **additive and idempotent by id** (built 2026-10-28):

- **Ids are preserved.** A list or item whose exported id is well-formed
  (`[0-9a-f]{32}`, the grammar above) keeps that id in the destination doc.
- **Skip on match.** A well-formed id already present in the doc (active or
  archived list; live, done or binned item — only a hard delete removes the
  key) means the row is the same thing and is **left exactly as it is**: no
  rename, no un-archive, no text / notes / placement / lifecycle update, no
  Focus change. The summary reports these as `lists_existing` /
  `items_existing`. Importing the same file twice is therefore a no-op, and a
  backup can be merged back without duplicating what is still here. There is
  no update path: the dump carries no per-item modified time to arbitrate
  with, `notes` is a mergeable text whose history an overwrite would discard,
  and an update would also undo whatever the user did to placement since the
  export. A replace mode, if ever wanted, is an explicit opt-in, never the
  default.
- **Ids are optional.** A missing, blank or malformed id (a hand-written
  file: `"id": "groceries"`, or no `id` key at all) is **minted fresh**. Such
  a row always imports and can never match, so hand-written files are not
  idempotent. Within one file an item's `listId` may still name a list by any
  string, well-formed or not — the mapping is by the file's own ids. A missing
  `listId`, or one naming a list the file doesn't carry, routes to `inbox`
  (the `delete_list` orphan rule); the file's `inbox` row and any row
  flagged `builtin` collapse onto the local `inbox` (a file from before
  the `event` register may carry a builtin `events` row: its items import
  into Inbox as ordinary items).
- **Concurrent imports of the same file** on two offline peers converge: the
  item inserts collapse to one item per id (the loser's order entry goes
  stale), and the duplicate ListMeta rows fall under the one-visible-list
  invariant above, with `reconcile` deleting the extra row.
- **Focus** refs are re-established only for items *added by this import*,
  appended after the doc's existing refs; refs to non-Open items drop silently. The dedup set is seeded with the doc's
  existing local refs, so preserved ids can never produce a duplicate ref.
- Everything else is lenient the same way: a blank `text` is an
  untitled item and is imported (since 2026-12-09; `items_skipped`
  stays in the summary and is always 0), an unrecognised lifecycle name degrades to Backlog, and a
  malformed `when` / `duration` / `place` / `view` is dropped
  rather than failing the file. One Loro commit, one undo step.

## Schema versioning & compatibility

This layout is a **breaking CRDT-schema change** from v1 (document-wide
`items` MovableList), and it is a **clean break** — no in-doc migration, no
legacy bridge, no data-carry-over guarantee while pre-release:

- The **wire protocol version stays at 1** (`spec/sync-protocol.md`): frames
  are unchanged and update blobs are opaque to the protocol, and with a single
  pre-release user there are no old clients to fence off at the handshake.
  The cutover is operational: export JSON on the old build, wipe the
  account/local databases, import on the new build. (Loro root containers
  are typed by (name, type), so v2 code opening stray v1 bytes sees empty
  containers rather than garbage — but don't mix them; wipe.)
- Pre-v2 accounts, local databases, and server op logs are simply discarded
  and re-created.

### Inbox rename (`main` → `inbox`) — a v2-internal cutover

Renaming the reserved list's stored id from `main` to `inbox` is a **stored-data
change, not additive**: the reserved literal appears in every reserved-list
item's `location` register and in the order-container name (`order/main` →
`order/inbox`). The container *shapes* are unchanged (only the reserved literal
and the `order/*` name differ), so **no schema-version renumber** — it stays v2 —
but it rides the same one-time **export → wipe → import** cutover as the v1→v2
break above, run once on the live doc at a clean checkpoint.

The cutover was a one-time export → edit → import; the importer no longer
aliases `main` ⇒ `inbox`. Exports carry `list_id: "inbox"` for reserved-list
items.

### Focus container — additive within v2

The `focus` container (`spec/focus.md`) is **additive within schema v2**: it
reinterprets no existing container, and Loro roots are typed by `(name, type)`,
so a focus-unaware v2 client simply never projects it. No version bump; the
sqlite migration (`001_init.sql`) is unaffected (opaque blobs).

### Workflow register — the v2 → v3 break

Replacing the v2 item fields `live` / `done_at`-as-state with the atomic
`lifecycle` workflow register (widening the open ladder to Backlog | Todo |
In Progress | Review) changes the meaning of every item's stored shape:
**schema version bumps to 3**. (`binned_at` keeps its v2 shape and meaning.)
Same clean-break policy as v1 → v2 — wire protocol stays 1, `001_init.sql` is
untouched (update blobs are opaque), and the cutover is the one-time
**export → wipe → import** at a clean checkpoint.

The JSON export carries `lifecycle: { state, at, fromState? }` for every item, with
`state` as a name — `"backlog" | "todo" | "in_progress" | "review" | "done" | "cancelled"` —
plus `binned_at` and the reflection stamps when present. `lifecycle` is
required on import; there is no mapping from the v2 `live` / `done_at` shape
(the v2 → v3 cutover was a one-time export → wipe → import and its importer
bridge has been removed). An unrecognized `state` name degrades to Backlog.

### Notes text container — the v3 → v4 break

`notes` changes from a whole-string LWW register to a mergeable `LoroText`
child of the item map (`spec/notes-plan.md`, Phase 1): **schema version
bumps to 4**. `text` stays a string register. Same clean-break policy as
before — wire protocol stays 1, `001_init.sql` is untouched, and the
cutover is the one-time **export → wipe → import** at a clean checkpoint.
A v4 build opening a v3 doc reads every item's notes as empty, and the
first notes write to such an item fails (`ensure_mergeable_text` refuses a
key that holds a plain value); do not mix, wipe.

The JSON export shape is unchanged (`notes` is a string in both), so a v3
export imports into v4 as-is; the importer writes non-empty notes into the
text container.

Loro realises a mergeable child as a root container with a derived name
(`🤝:…>notes`) plus a small binary marker in the parent map slot. Diff
translation therefore routes text diffs by event path
(`[items, item map, text]`), not by target container.
