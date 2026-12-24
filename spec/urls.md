# URLs

Shareable, bookmarkable addresses for items, lists and the built-in
views. Web client only for now; the token grammar is client-agnostic so
the CLI and future native clients can accept and print the same strings.

## Grammar

The whole address lives in the URL fragment. One self-describing token:

```
url    = <origin> <path> "#" token
token  = "item_" id | "cal_" id | "list_" id
       | "inbox" | "focus" | "cal" | "assigned" | "done" | "bin"
       | "files"
id     = [0-9a-f]{32}          -- uuid-v7 hex, same as ItemId / ListMeta.id
```

Every doc has an `inbox` (`sharing-plan.md`). `#inbox` is the combined
Inbox, every open doc's as one queue (`inbox-plan.md` "One Inbox",
2026-11-25), and the only Inbox URL: its workspace filter is a device
preference, and no URL names one doc's Inbox. A user list's id is unique
across docs, so `#list_<id>` carries no doc: the client searches every
open doc for it, as it does for items.

One further token is a credential, not a route: `#invite_<secret>`
(`secret = [0-9a-f]{64}`) is a sharing link (`sharing-plan.md`
§Invites). It is consumed at the very start of the page load (parked in
`sessionStorage`, fragment stripped with `history.replaceState`) before
the router runs, so it is never mirrored into the address bar or
history and the secret never reaches the server. A link pasted into a
tab already running the app is a fragment-only navigation with no page
load, so the workspace's `popstate` handler runs the same capture before
routing and the address bar is rewritten to the view on screen.
`parseHash` does not recognise it; `parseInviteHash` does.

`#files` is the Files page, every open workspace's attachments as one
list (`attachments.md` "Files page", web, 2026-12-24; the Mac has the
page with no URL, reached from Search).

`#cal` is the calendar, both lenses: the agenda and the
week grid share one token, and which one it opens is the device's
calendar preference (`calendarLens.ts`, the last pick on the header's
Agenda / Weekly switch), or the lens already on screen when the route
lands on the calendar it is showing (Back, a close's pop). Switching
lens is a preference change, not a navigation: the address stays
`#cal` and no history entry is pushed.
`#cal_<id>` is the calendar anchored on an item: the same item as
`#item_<id>`, opened over the calendar instead of its home view (see
§Resolution). Reserved, not yet parsed (`calendar-plan.md`): a day
anchor in the same shape (`cal_2026-07-13`); a day is not an id, so the
day and item anchors never collide.
Every place has exactly one token: there are no aliases, and a retired
token (`#list_inbox`, `#list_events`, `#upcoming`, `#calendar`,
`#upcoming_<id>`, consolidated 2026-12-05) is ignored like any other
unknown hash. Anything else is ignored: the client keeps whatever it was showing.
There is no `#home`: a bare URL (no fragment) restores the last view
from local prefs, as before URLs existed.

## Why the fragment

- **The server learns nothing.** Item and list ids only ever exist
  inside encrypted update blobs. A path URL would put them in access logs
  for the first time; a fragment never leaves the browser. This keeps
  the "server is dumb" property (`spec/architecture.md`) intact.
- **No server route.** `web.rs` serves `/` and a flat set of files. The
  fragment needs nothing new and works cold on a fresh device, with no
  service worker fallback.
- **Trivial to migrate.** A native deep link (`monoplan://item_<id>`) or
  a future path scheme carries the identical token.

## Why not Loro container ids

Loro addresses a child container as `<counter>@<peer>`: peer-relative,
opaque, and it would leak the creating device's peer id into every
link. The uuid keys in `items` / `lists` are the stable public identity
by design (`spec/data-model.md`).

## Item URLs name only the item

`#item_<id>` carries no list and no doc. uuid-v7 is globally unique, so
the client resolves the id by lookup and the link survives the item
moving between lists (and, once sharing lands, between docs: the
client will search every loaded doc, which it must hold anyway for
cross-doc Focus refs, `spec/focus.md`). A `doc_id` on the wire is a
routing key, never identity (`spec/sharing-plan.md`).

## Resolution (web)

Opening `#item_<id>`:

1. Look the id up in the store. If found, navigate to the view that
   shows it (Bin if binned, Done if closed — done or cancelled — else its home: the
   calendar for an event, its list otherwise; an archived home list still
   resolves) and open the item. An Open event opens over the calendar
   whether or not its row is on the agenda (a past event has no day there).
2. If not found, hold the id as *pending* and retry on every store
   change until the user navigates elsewhere. This covers a link
   opened on a device that hasn't synced the item yet. Nothing is
   shown for a pending id; a permanently deleted item simply lands
   the user on their restored view.

Opening `#cal_<id>` resolves the id the same way (including the
pending retry) but lands on the calendar whatever the item's home: a
task with a `when` from any list, a ticked task still on
today's agenda, an event. Which lens follows the device's calendar
preference (`calendarLens.ts`, the last one picked with the header's
Agenda / Weekly switch): the week grid when that is the preference and
the grid draws the item (it has a `when`), the agenda otherwise. Only a
binned item still goes to the Bin, since neither lens shows one. The
row menu's "Open in calendar" makes the same jump.

The address bar shows the anchor back (2026-12-05): an item open over
either calendar lens is `#cal_<id>`, so a reload or Back lands on the
calendar rather than the item's home list. Anywhere else it is
`#item_<id>`. A route that lands on a different view than its token
names (an event's `#item_<id>` opening over the calendar, a binned
item's `#cal_<id>` going to the Bin) is rewritten in place, no extra
history entry. A copied link ("Copy link") is always the plain
`#item_<id>`.

Opening `#list_<id>` for an unknown list is ignored.

## Address bar mirroring

The address bar always reflects `(view, openItem)`: an open item wins,
so the URL is the item's token while an item is open (`#item_<id>`, or
the calendar lens's anchor, §Resolution) and the view's token
otherwise. "Open" here means explicitly entered (row open, Enter, a
Find pick, a link). The side panel passively following the list
selection does not count: the URL stays on the view token until the
user actually focuses the item, either by opening it explicitly or by
clicking into the panel, which promotes the passive open. Handing
focus back to the list from the panel (Escape, or Enter in the title)
demotes it again: the panel keeps showing the item, but the URL
returns to the view token. In the side panel, "open" is therefore
"has focus", so the address bar behaves the same whether the item is
in the modal or the panel. The same distinction decides what survives
the panel losing its room (a narrow window): a
focused item carries over to the modal shell, a passive one
closes rather than popping up unasked, and the panel re-follows the
selection when the room comes back. Which shell hosts the item (side
panel, floating sheet) follows the viewport alone and is
never a preference. Board vs list mode and lane visibility are prefs,
not URL state: the URL names *what*, prefs name *how*.

History entries:

- A view change pushes an entry. Navigating to another view (nav,
  `[` / `]`, digits, a Find pick of a view) also closes the entered
  item: the URL becomes the new view's token and the side panel goes
  back to following that view's selection. The item's own entry stays
  below, so Back returns to it. A route that reveals an item switches
  view and opens it in one step, so that switch does not close it.
- An explicit item open (row open, Enter, a Find pick, a link) pushes
  one entry, so Back closes the item. Switching from one open item to
  another replaces it. Selection-driven passive opens (the side panel
  following the list selection) never touch the URL; arrowing away from
  an explicitly opened item replaces its entry with the view's token in
  place, so arrowing through a list never grows history.
- Closing the item pops the entry its open pushed (so Back and close
  land on the same place); demoting a side-panel open to passive
  (focus handed back, or the panel swapping to its multi-select
  surface) pops the same way, so a focus-in / focus-out cycle in the
  panel leaves history unchanged.
- Boot writes the initial hash with a replace, never a push.

Back / Forward and hand-edited hashes apply the route the same way a
pasted link does.

## Affordances

- "Copy link" in the item dialog menu (available for binned items too),
  the row context menu (one link per line for a multi-selection), and
  the list context menu in the nav. The link's origin and path are the
  page's own. "Copy link" is disabled on an accountless
  (anonymous) session only; being offline does not hide it, the link is
  the same either way.
- Notes and titles linkify http(s) URLs. A link to this app's own
  origin and path whose hash parses is rendered as an internal link:
  a plain click applies the route in place instead of opening a tab.
  This is the item-to-item reference mechanism; there is no reference
  field in the data model.

## Native Mac item titles

Only the editable title in the item panel handles HTTP(S) URLs. Read-only
titles remain plain text. The editor shows links in accent blue with a
lighter typographic underline. Clicking places the caret. While the caret
is inside a URL, a preview above it shows a link icon, the destination
and an Open button. Selecting text hides the preview. Command-click or
Option-click opens directly in the default browser, including for links
to the web app.
