# CLI

Primary CLI client. Also the integration test surface for everything below the GUI.

## Binary

Single binary `monoplan`. Subcommands:

### No account (local-only workspace, built 2026-10-27)
No account is needed to use the CLI. The first doc command on a fresh install creates a **local-only workspace** (`crates/engine/src/bootstrap.rs`): a doc id and a DEK minted locally, the doc seeded with the same onboarding item in the Inbox ("👋 Welcome to Monoplan") a signup or the web client gets, and a profile written with no device token. Every command and the daemon then work against it exactly as for an account's device, minus the server: the host never connects, replies carry `local_only` and never an offline notice, `monoplan auth status` says `local-only workspace`, `daemon status` says `local only (no account)`. It is the CLI's counterpart of the web client's anonymous session (`auth.md` §Device pairing).

- `monoplan auth signup` from that state **adopts** the workspace: its DEK becomes the Home DEK and its doc id is sent as `primary_doc_id`, so nothing is copied or re-encrypted and the whole local history ships on the first connect. The command says so (`Your local workspace is now this account's Personal workspace.`) and syncs right after the recovery code is confirmed.
- `monoplan auth login` / `recover` from that state **discard** it (the account's doc replaces it; merging two seeded histories is not built, same as the web). They say so and ask for confirmation first, pointing at `signup` (keeps it) and `workspace export-json` (saves a copy).
- `monoplan auth logout` on a local-only workspace does nothing (`Not logged in (the local workspace is kept).`); `monoplan db clear` is the way to erase it, and always asks (`--force` when not a TTY), then re-seeds a fresh one under the same id and key.
- Verbs that need a server (`workspace share …`, `auth password`) fail with `no account on this install; …`.
- A local-only profile holds exactly one workspace; `workspace` has no verb to create a second (`auth.md` §One workspace per accountless install). Signup is the gate to more.
- The macOS app (2026-11-05) creates one itself whenever there is no profile (`monoplan-ffi::ensure_local_workspace` wraps `bootstrap::open_or_init_at`) and hosts it like any other; its account sheet runs `signup::signup` (adopts it) or `login::login` (replaces it, after saying so). See `mac-window-plan.md` "Accountless, natively".

### Account (`monoplan auth …`)
- `monoplan auth signup [--server URL]` — interactive: email, password, recovery code shown once and typed back; then syncs. The body is `signup::signup` (`Credentials` → `Outcome { account_id, recovery_code, adopted }`), the same split as `login`
- `monoplan auth login [--server URL]` — interactive: email, password. `--server` defaults to `https://alpha.monoplan.app` (or `MONOPLAN_SERVER`); the dev stack is `MONOPLAN_SERVER=http://127.0.0.1:8000`. The body is `login::login`, shared with the app's sign-in sheet (`monoplan-ffi::login`)
- `monoplan auth logout` — stop the host, revoke this device on the server (`POST /api/account/logout`, `auth.md` §Token model), wipe the profile. The revoke is best-effort with a 10 s bound: if the server cannot be reached the wipe still happens and a warning says the device stays listed until it is removed from another device. A token the server no longer knows (401) counts as revoked. The apps' Sign Out is the same call through `monoplan-ffi::logout`.
- `monoplan auth recover` — interactive: email, recovery code, set new password
- `monoplan auth password` — change password (logged in)
- `monoplan auth delete-account` — delete the account on the server (`auth.md` §Account deletion). Prints what goes (every owned workspace for everyone, membership in shared ones, every device) and the `workspace export-json` hint, asks for the email typed back and the password, re-verifies the password with the server, then wipes the profile like `logout`. A wrong password or a mismatched email changes nothing.
- `monoplan auth status [--json]` — account email + id, device id, server URL. Read-only against local state; never opens a WS and never starts the daemon. On a local-only workspace: `Account: none — local-only workspace`; `--json` has `local_only: true` and null identity / server fields.

### Devices
- `monoplan auth device ls` — list (not built in the CLI yet)
- `monoplan auth device revoke <device_id>` (not built in the CLI yet)

### Workspaces
`monoplan workspace …` groups the verbs that act on a workspace as a whole: `create`, `delete`, `status`, `share`, `export-json` and `reconcile` (an accountless install has one workspace and cannot create another, `auth.md` §One workspace per accountless install).

**Selecting a workspace: `-w <workspace>` (built 2026-10-28).** A root-level flag: it comes before the verb (`monoplan -w Work item ls`), never after it, so the help of commands that do not take it never lists it. Omitted means the Personal (Home) workspace, never "all": a CLI invocation is single-doc, which is a deliberate divergence from the web client's merged agenda / starred lenses (`sharing-plan.md` §Decisions); the exceptions are `agenda --all` (§Items) and `starred --all` (§Focus), both 2026-11-05, and `find` (§Items, 2026-11-13), which the daemon serves over every open doc for the native clients. `<workspace>` is the doc's name (`data-model.md` `doc_name`, matched case-insensitively and trimmed; an ambiguous name is an error that lists the matches) or its full doc id. `personal` and `home` name Home, which is never named in the doc. The daemon resolves it against the docs it has open, so the error for an unknown name lists what this install can open; a local-only install has exactly Personal, and any other `-w` fails with that list. Every doc command takes it (`item …`, `bin`, `places`, `agenda`, `starred`, `list`, `workspace status`, `workspace export-json`, `workspace reconcile`); the `workspace share` verbs take it instead of a positional doc (Home can never be shared, so omitting it there is the 403 the server would give); `auth …`, `db …` and `daemon …` refuse it.

The set of workspaces the CLI can open is `secrets.toml`'s `[docs]` table: one entry per membership, written by login / recover, extended by `workspace create` and `workspace share accept`, and shrunk when the server closes a doc (`DocClosed`, see "Process model"). A membership gained elsewhere after login (joined or created in the web client) is unknown to this install until `auth login` runs again; refreshing from `GET /api/docs` on connect is not built.
- `monoplan workspace create <name>` (built 2026-11-05) — create a workspace the account owns and open it in the running host at once (`Request::CreateWorkspace`, answered with `WorkspaceCreated { doc_id, name }`): the host mints a DEK, wraps it under the Home DEK for `POST /api/docs`, writes it to `secrets.toml`, seeds the doc (the built-ins only, like the web client's `createDoc`), names it, and opens it on its live socket so the seed is pushed; no restart, and `-w <name>` selects it from the next command on. Refused with `-w`, with a blank name, and on a local-only install (no server to own the doc). The macOS app's File › New Workspace… sends the same frame to its in-process host (`mac-window-plan.md`). Rename is not built in the CLI; the Apple apps rename through `monoplan_api::lists::rename_workspace` (`Engine.rename_workspace`, 2026-11-16: `Doc::set_doc_name` on the named doc, Home and a blank name refused).
- `monoplan -w <workspace> workspace delete [--yes]` (built 2026-11-05) — delete a workspace you own, on the server and on every device (`Request::DeleteWorkspace`, answered with `WorkspaceDeleted { doc_id }`): after a confirmation prompt (`--yes` skips it) the running host sends `DELETE /api/docs/:id`, which the server refuses for Personal (403; the CLI refuses it before asking), for a doc you do not own (404) and while other members remain (409), and on success forgets the replica, the key in `secrets.toml` and the local rows the way a `DocClosed` does. Other members' hosts get `DocClosed`; this device is unbound silently, which is why the local forget is explicit. `-w` is required. The macOS app's Delete workspace (the page's heading menu) runs the same frame after a native typed-name confirm (`mac-window-plan.md`).
- `monoplan workspace status [--json]` — the selected workspace's doc id, last successful sync timestamp, whether unsynced local changes exist (there is no sync position to print: a device pulls by what its doc holds). Read-only against local state; never opens a WS and never starts the daemon. On a local-only workspace: `Sync: none — local-only workspace`; `--json` has `local_only: true`.
- `monoplan workspace export-json [--out PATH]` — semantic export of the selected workspace: built-in/user lists plus items/lifecycle/timestamps as regular JSON. Defaults to stdout; `--out` writes a file. This is a portability dump, not a CRDT backup/restore format. Works without an account. Import is web-only today (the sidebar's "Import JSON"); its skip-on-match semantics are in `data-model.md` "JSON export / import".
- `monoplan workspace reconcile [--keep-days N | --no-sweep]` — run `Doc::reconcile_with` on the selected workspace (`data-model.md` "Reconciliation"): drop stale and duplicate order entries, materialise entries for open fallback-tail items, prune dead focus refs, delete duplicate list rows, and **sweep** the order entries of items done, cancelled or binned for longer than `--keep-days` (default 30; the cutoff is computed on the client's clock). A swept item that is later un-done or restored lands at the end of its list. `--no-sweep` is the structural repair alone. Prints `Repaired N entries.` or `Nothing to repair.` Changes nothing visible and is never undoable (commit origin `sweep`). Nothing schedules it; this is the only caller. Works without an account.
- `monoplan -w <workspace> workspace share link [--expires-days N]` — print a single-use invite link for a workspace you own (`<server>/#invite_<secret>`; shown once, the server cannot rebuild it). Refused for the Personal workspace.
- `monoplan -w <workspace> workspace share pending` — unused links (id, created, expires)
- `monoplan -w <workspace> workspace share revoke <invite_id>`
- `monoplan workspace share accept <link-or-secret>` — join the workspace behind a link; stores its DEK in `secrets.toml` and stops a running daemon so the next command boots the joined doc (its first pull, with an empty vector, brings the whole doc).
- `monoplan -w <workspace> workspace share members`
- `monoplan -w <workspace> workspace share remove <email>` — owner removes a member (resolved through the member list; never yourself, never the last owner). Forward-only: they keep what they already synced.

### Items
- `monoplan item add <text> [--list <list>] [--top]` — `<text>` of `-` reads from stdin; one item per non-blank line. New items are created in **Backlog** (the workflow register is omitted), appended to the list; `--top` (built 2026-11-14) puts them above the list's open items instead, in the order given, in one commit. Inbox is a queue (`spec/inbox-plan.md`), so `--top` with the default list is an error; new items go to its end. The iOS capture's typed call passes `top`, which the core ignores for Inbox.
- `monoplan item ls [--list <list>] [--done] [--json] [--newest]` — Inbox lists in queue order, oldest arrival first; `--newest` (Inbox only) reverses it. Inbox leaves out items that have a date: `agenda` shows those (`spec/inbox-plan.md` "Membership"). Rows carry a trailing ` @<when>` (with `+<len>` glued on when a timed `when` has a duration, e.g. `@2026-09-12T14:00+1h30m`, or an all-day one spans more than a day, in whole days: `@2026-09-12+3d`), and ` at:<place label>` when set; `--json` adds `when` / `duration` (minutes) / `place` (`{label, lat?, lon?, address?, ref?}`) fields (omitted when unset)
- `monoplan item show <item_id> [--json]` (built 2026-11-13) — one item, whatever its state (open, closed or binned): the `ls` row, then its notes under a blank line when it has any. `--json` is one object of the `item ls --json` row shape plus `notes` (plain text, `""` when empty), `list_name` (omitted for the reserved lists, which have no `ListMeta` row) `list_icon` (the list's emoji, omitted when it has none) and `starred` (the item is Open and in the Home doc's Starred lens, whichever workspace it lives in). An unknown id is an error (`item not found: <id>`). The native clients' item page reads this.
- `monoplan item set <item_id> <flags…>` — every per-item field as a flag, so one call can set several; at least one is required. Each flag is its own core setter and its own commit, applied in the order below; the first error stops the sequence and the writes before it stand. Duration and coordinates are parsed before anything is written; dates are validated by the core at write time.
  - `--text <text>`
  - `--list <list>` — move (append) to that list
  - `--event` / `--task` (built 2026-11-16) — mark the item an event (it happens on its date: it goes by when the date passes instead of going overdue), or a task again. `--event` needs a date; `--when` in the same call counts (`spec/events-plan.md`)
  - `--pos <pos>` (built 2026-11-14) — 1-based position among the list's open items, the slot the item ends up in; past the end clamps to the end. Alone it reorders the item within its own list (one `mov` on the order container); with `--list` it is where the item lands there instead of the end. The iOS list page's drag sends it (`Request.reorderItem`). Inbox keeps arrival order: `--pos` alone on an Inbox item is refused, and with `--list inbox` it is ignored (the item goes to the end) with a `note:` line after the id
  - `--lifecycle <backlog | todo | in_progress | review | done | cancelled>` — set the workflow state (`in-progress` is accepted for `in_progress`). `in_progress` stamps `started_at` on first entry; `done` stamps `done_at`; `cancelled` is closed like Done but stamps nothing (not a completion). The names are the core's canonical ones, the same `state` that `--json` outputs print.
  - `--when <YYYY-MM-DD[THH:MM] | ->` — set (all-day or timed) or clear (`-`) the planned date; validation is the core's (`spec/calendar-plan.md`). A timed value on an item with no duration defaults it to 60 minutes; clearing also clears the duration. A timed value is local time, and floating unless the item is fixed to a zone, which it then stays in. `YYYY-MM-DDTHH:MM[Zone]` is accepted too and means that time in that zone.
  - `--zone <IANA zone | ->` (built 2026-11-23) — fix the item's time to a zone (`Europe/London`), so it is one instant wherever it is read, or make it floating again (`-`) at the time this device shows; `spec/calendar-plan.md` "Fixed instants". With `--when`, the time given is in that zone. Alone, it keeps the clock digits and changes the zone they are in. Needs a timed `when`; a zone the device's tzdata does not know is refused. Rows always show local time: a fixed item's text row adds ` tz:<zone>` after the `@` tag, and its `--json` row carries `when_zone` beside the local `when`.
  - `--when-suggested <YYYY-MM-DD[THH:MM] | ->` (built 2026-11-13) — raise a pending date suggestion on the item (the `when_suggested` register, same shape and validation as `--when`), or dismiss it (`-`); `spec/calendar-plan.md` "Typed date phrases". It is a question, not a date: nothing reads it as one until it is answered. Accepting it is `--when` with the same value, which clears it. The CLI reads no dates out of titles itself; the flag is what the iOS app writes (`Request.setText` / `setWhenSuggested`).
  - `--duration <minutes | [Nd][Nh][Nm] | ->` — set (`90`, `1h30m`, `2h`, `45m`, `3d`, `1d2h`) or clear (`-`) the duration in whole minutes; range (`1..=525600`, one year) is the core's. Beside an all-day `when` the length counts whole days (`spec/calendar-plan.md`), so `3d` makes a three-day span; `ls` shows it as `+3d` only past one day.
  - `--assign <account id | me | ->` (built 2026-11-17) — assign the item to one member of its workspace, or unassign it (`-`); `spec/sharing-plan.md` "Assignment". The id is an account id as `share members` prints it and is not checked against the member list; `me` is the profile's own account and is refused on a profile without one. `--json` rows carry `assignee` when set.
  - `--place <label | -> [--coords <lat>,<lon>] [--address <text>] [--new-place]` — set (a label, optionally with WGS84 decimal-degree coordinates and a display address) or clear (`-`) the place; validation is the core's (`spec/place-plan.md`). No lookup from the CLI, but a bare label that matches a known place (case-insensitively, whole label; known places are account-scoped, so one on an item of any open workspace counts, not only the `-w` one) takes that place whole, coordinates and address included; `--new-place`, `--coords` or `--address` write exactly what was given. The three companions require `--place`.
  - `--star [pos]` — add a Starred reference (default the top, as the web and iOS star does, since 2026-11-13; `pos` is 1-based, `end` appends). Starred is Home's: with `-w` on another workspace the reference is written to Home as a foreign ref (`focus.md` "Foreign refs"), never to that workspace's doc; no-op if already starred or not Open. Conflicts with `--unstar`.
  - `--unstar` — remove the Starred reference (item untouched)
- `monoplan places [query] [-n N] [--json]` (built 2026-11-13) — the account's known places (`spec/place-plan.md` "Reuse"): the places already on items of every open doc (not only the `-w` one), deduped, most recently used first; `query` keeps those whose label or address matches, `-n` caps the count (0, the default, is no cap). Rows print as `<label>  (<address>)  x<count>`. `--json` is an array of the place fields (`label`, `lat?`, `lon?`, `address?`, `ref?`) plus `count` and `last_used` (unix millis). The native clients' place editor reads this before asking a geocoder. `--items` (built 2026-11-14) lists the Open items that carry a place instead (not closed, not binned; events included; a place without coordinates counts), each doc's in its own item order, with `query` matching the place as above and `-n` capping the rows; `--closed` (built 2026-11-17, only with `--items`) adds the closed ones (Done, Cancelled), still never the binned. The daemon serves it over every open doc whatever `-w` says, rows tagged `  [Work]` / `  [Personal]`; `--json` is the `item ls --json` row plus `list_name`, `doc_id` and, when the doc has one, `doc_name`. It is what the iOS Map page reads.
- `monoplan find <query> [-n N] [--json]` (built 2026-11-13) — search (`spec/search.md`): items and lists of every workspace this install can open, so like `agenda --all` it takes no `-w`. Every word must match and the last is a prefix; the core ranks, and the command applies the web Find's surface policy: merge the docs by score, lists above items, at most `N` (default 50). Binned items and archived lists are included; an empty query finds nothing. Rows print as `<kind>  <id>  <title>  (<list>)  (archived)  [<workspace>]`. `--json` is `[{ kind: "item" | "list", id, title, doc_id, doc_name?, list_id?, list_name?, state?, icon?, archived?, dated?, score }]`: `state` is an item's lifecycle name (the workflow states plus `binned`), `icon` a list's emoji, `archived` present (true) for an archived list or an item in one, `dated` present (true) for an item with a date. It is what the iOS search field reads.
- `monoplan item bin <item_id>` — set the bin mask (`binned_at`); the workflow register is preserved
- `monoplan item restore <item_id>` — clear the bin mask only; reveals the preserved workflow state (Backlog / Todo / In Progress / Review / Done / Cancelled)
- `monoplan item duplicate <item_id> [--star]` (built 2026-11-14) — a new item in the same list with the original's text, notes, `when`, duration, place and assignee; prints the copy's id. The copy of an open item keeps its workflow state and sits directly after the original; the copy of a closed one is a Backlog item at the end of the list. A pending `when` suggestion and any Starred reference are not copied; a binned item is refused. One commit per copied field, not one in all (`Doc::duplicate_item`). `--star` stars the copy too when the original is starred, in the Starred slot directly below it (Home's lens, as `item set --star`); under an unstarred original it does nothing. The iOS row menu's Duplicate calls it (`Request.duplicateItem`), with `--star` from the Starred page.
- `monoplan agenda [--days N] [--past N] [--today YYYY-MM-DD] [--json]` — Open dated items by day: Today first (always shown, with overdue rows folded in, oldest first: Open tasks whose `when` is over, tone `overdue`), then each non-empty day up to `N` days out (default 14). A day's own rows are in three bands (since 2026-11-17, `spec/calendar-plan.md` "Within a day"): all-day events, timed rows by the clock, then untimed tasks. Rows carry the same `@` / `at:` tags as `ls` plus a trailing `(overdue)` tone; an event's `when` before today places nothing, so an event with only a past `when` is not listed. Events place by the same rules (there is no `Unscheduled` group since 2026-11-16: an event always has a date). A done task is not listed (since 2026-11-22, `spec/calendar-plan.md` "Completed today"). A done event stays on its `when`. A repeating event is on each day it falls on, its row's `when` the occurrence's and `repeat` its rule (since 2027-01-01, `spec/events-plan.md` "Repeating events"). `--today` overrides the local date, for scripts and tests. `--json` emits `[{ day, today, rows: [{ id, text, list_id, list_name?, list_icon?, state, event?, when?, repeat?, duration?, place?, assignee?, tone }] }]` (`list_name` and `list_icon` for an item in a list, absent for one with none; `assignee` is the account id an item is assigned to, since 2026-11-19, which the calendars draw as a small avatar; `tone` is `neutral` or `overdue`). `--all` (built 2026-11-05) merges every workspace this install can open into the one agenda, the exception to the single-doc rule of §Workspaces (it takes no `-w`): one placement and order across every doc's items, each row tagged `  [Work]` / `  [Personal]` (`--json`: `doc_id`, and `doc_name` when the doc has one), the Home doc's `calendar_hidden_docs` left out as on the web calendar. The daemon runs it over its open docs; it is what the iOS Agenda tab reads. `--past N` (built 2026-11-16, default 0) adds the days gone by, back to `N` days before today: each non-empty one is a group ahead of Today, oldest first, so Today is no longer the first group. A past day holds the events whose `when` is on it, done or not, tone neutral; a done task is never on one. An Open task with a past `when` stays in Today's overdue fold only. The iOS Calendar page reads a year back (`Engine.agenda(days, past_days)`) and opens scrolled to Today; the widget, the Mac tray and the Mac window read none.
- `monoplan done [-n N] [--since DATE] [--count] [--json]` (built 2026-11-11) — what got finished in the selected workspace, across every list (events included), newest first, grouped by the local day it was ticked: a `YYYY-MM-DD  Wed` header, then `  <id>  [x] <text><tags>  (<list name>)` rows with the same `@` / `!` / `at:` tags as `ls`. An item is listed while its workflow register says Done and it is not binned, at the register's `at`; the `done_at` reflection stamp is not read (it is never cleared, so a reopened item still carries one), and Cancelled is not a completion. `-n` caps the count; `--since` keeps items done on or after a local day, written `YYYY-MM-DD` or relative as `7d` / `4w` (`0d` is today). Neither given: the last 20. `--since` alone: the whole window. Prints `Nothing done.` when empty. `--json` is a flat array of the `item ls --json` row shape, same order. `--count` (2026-11-13) prints only how many items match, as a bare number: `--since` narrows it, `-n` does not cap it, and with neither it is the whole history (the iOS Done title reads it). No `--all` and no week / month flags: a period is a `--since` date.

Lifecycle is the atomic `lifecycle` workflow register (`[state, at]`, states Backlog | Todo | In Progress | Review | Done | Cancelled) masked by the orthogonal `binned_at` bin flag — see `spec/data-model.md` "Lifecycle". `item set --lifecycle` writes the register `[state, now]` (and clears any bin mask) in a single commit; re-applying the current resolved state is a no-op. `ls` boxes carry a one-character state mark (` ` backlog, `-` todo, `>` in progress, `?` review, `x` done, `/` cancelled, `~` binned). `ls` hides closed items (Done and Cancelled) unless `--done`; `agenda` never shows cancelled items.

### Focus
The curated single-tier Focus lens (`spec/focus.md`), named "Starred" on every user-facing surface including the CLI (since 2026-10-26). References items across lists; the item stays in its home list.

- `monoplan starred` — list the Starred view (Open referenced items, in curated order); `--json` for machine output. `--all` (built 2026-11-05) is the full lens of `focus.md` "Foreign refs": Home's entries with each cross-workspace ref resolved in the doc it names, entries whose doc is not open or whose item is missing or not Open left out, every row tagged `  [Work]` / `  [Personal]` (`--json`: `doc_id`, `doc_name` when the doc has one, and `list_name`). Lists only and takes no `-w`; `mv` stays per workspace. The daemon runs it over its open docs; it is what the iOS Starred tab reads. It never prunes: dropping a dead foreign ref stays with the client that observes the close
- `monoplan item set <item_id> --star [pos]` / `--unstar` — add or remove a reference (see "Items")
- `monoplan starred mv <item_id> <pos>` — reorder within Starred. `starred mv <item_id> --after <other_id>` (built 2026-11-14) puts it directly under another starred item instead: a position counts every live entry, including the foreign refs a client cannot resolve, so a client showing `starred --all` names the neighbour. The iOS Starred page's drag sends it (`Request.moveStarred`; position 1 for a drop at the top)

`monoplan focus [add|rm|mv]` is the hidden pre-rename spelling and keeps working; the IPC frame is still `DocCmd::Focus`.

Marking a starred item `done` removes it from Starred automatically; binning/deleting drops it from the view.

### Lists
- `monoplan list ls` — active lists only by default; `--archived` shows only archived lists, `--all` shows both. `--json` output includes `archived_at` (null for active lists), `icon` (the list's emoji, omitted when it has none) and `open` (how many Open items the list holds: not closed, not binned).
- `monoplan list add <name>`
- `monoplan list rename <list> <name>`
- `monoplan list icon <list> [emoji]` — set the list's emoji, or clear it when none is given. Refuses for `inbox`.
- `monoplan list archive <list>` — remove a list from the active workspace without touching its items, ordering, or metadata (`spec/data-model.md` "Archived lists"). Refuses for `inbox`.
- `monoplan list unarchive <list>` — restore an archived list to the active workspace.
- `monoplan list delete <list> [--yes]` (built 2026-11-16) — delete a user list: every item it holds moves to the end of Inbox's queue, and its open items are binned (done and cancelled ones stay closed in Inbox, already-binned ones stay binned) (`spec/inbox-plan.md`; `--bin` and the move-to-Inbox default dropped 2026-11-16). The thin client asks first, naming the list and its open count (one `list ls --json` round trip); `--yes` skips that. One undo step. Refuses for `inbox`.

Noun groups are singular (`item`, `list`, `workspace`, `daemon`, `bin`, `db`); `monoplan lists …` is a hidden alias of `list`. Views that return a collection and carry no verbs (`agenda`, `starred`, `done`) keep their own names.

Archive shelves a list intact; delete drops it and bins its open items.

### Bin
Binning and restoring an item are `monoplan item bin` / `item restore` (see "Items"); the namespace is the bin itself.

- `monoplan bin show`
- `monoplan bin empty`
- `monoplan bin rm <item_id>`

### Status

### Db
- `monoplan db status` — profile directory, path and size of `monoplan.sqlite` (the whole local database: every open doc, not just Home). Read-only; never opens a WS.
- `monoplan db clear [--force]` — truncate the doc store (`wal` + `snapshots` + `chain_ends`), forget what the server is believed to hold, reset the chain and mint a new peer id, **keeping** account identity (so it does not log you out); the next command starts a daemon that rehydrates from the server. Refuses while a daemon is running. If there are unsynced local ops, prompts for confirmation (TTY) or refuses with an error (non-TTY) unless `--force` is passed. On a local-only workspace everything is unsynced, so it always asks, and afterwards re-seeds the onboarding doc under the same id and key rather than leaving an empty one.

### Daemon
- `monoplan daemon start` — run the resident process attached to the terminal (`spec/daemon-plan.md`). Refuses if one already holds the profile. Bare `monoplan daemon` prints help; starting is always explicit.
- `monoplan daemon start --detach` — what a client runs to start it: prints one readiness line on stdout (`ready` / `already-running` / `error: …`) and keeps running; stderr goes to `engine.log` in the profile dir.
- `monoplan daemon stop` — ask it to exit and wait until the profile is released.
- `monoplan daemon status` — `not running`, or `running  pid N  build B` followed by `online`, the offline notice, or `local only (no account)` (and noting when the build differs from this executable's).
- `monoplan daemon install` / `uninstall` — run the daemon at login: a launchd agent (`~/Library/LaunchAgents/app.monoplan.daemon.plist`, `gui/<uid>` domain) on macOS, a systemd user unit (`~/.config/systemd/user/monoplan.service`) on Linux. Both run `monoplan daemon start` from this executable's resolved path, pinned to the active profile via `MONOPLAN_DATA_DIR`, stderr appended to `engine.log`. Restart on failure only, so `daemon stop` sticks until the next login; `install` is idempotent and also (re)starts it now. Stops a hand-started daemon first so the agent's instance owns the profile. `logout` uninstalls (a purged profile would fail at every login). `daemon status` notes `installed` when stopped. This is the CLI's own path on every platform; the macOS app runs a separate engine on its own profile (`spec/daemon-plan.md`, amendment 2026-11-15) and has nothing to do with it.

## Process model

One binary, two roles. (The Apple apps run the same loop in-process, `monoplan-ffi::Engine`, on profiles of their own with no socket: the CLI never talks to them, `spec/daemon-plan.md` amendment 2026-11-15.) `monoplan daemon` owns the profile for as long as it runs: the sqlite file, the Loro doc, the DEK, the server WebSocket, and a Unix socket in the profile dir. Every other doc command is a thin client: it connects to that socket, sends the parsed command, prints the reply, and exits. Clients never open sqlite and never hold a key.

Dispatch, at the top of `Cli::run`:

- Doc commands (`item …`, `agenda`, `done`, `starred`, `list`, `bin`, `workspace export-json`, `workspace reconcile`) open the profile through `bootstrap::open_or_init`, which creates the local-only workspace on a fresh install (holding `engine.lock` while it writes, so a racing second command waits and finds it), then are forwarded as a `DocCmd` and their output comes back as text. `item add -` reads stdin in the client; `workspace export-json --out` writes the file in the client. A hand-run `monoplan daemon start` on a fresh install creates the workspace the same way.
- `status` and `db status` are direct, read-only sqlite reads and never contact or start the daemon. `db clear` refuses while a daemon is running.
- `signup`, `login`, `recover`, `password` and `logout` work on the profile files, so each first stops a running host and holds `engine.lock` until the files are written (`host::claim`, given the CLI's `client::SocketControl` to stop the host with), keeping the app and any auto-spawn out meanwhile; `login` and `recover` then sync through a fresh host, which is what starts it (or the app, if it re-hosted first).
- `share` is HTTP against the server and runs in the client.

### Starting the daemon

A client that finds no daemon starts one: it spawns `monoplan daemon --detach` from its own executable (`current_exe()`), in a new session (`setsid`), with the profile dir passed explicitly, and blocks on the child's first stdout line. Two clients racing to start it resolve through `engine.lock`: the loser prints `already-running` and exits, and its parent connects normally. The first start prints one stderr line (`started monoplan daemon (pid N); …`).

A client that finds `engine.lock` held but the socket not answering is looking at a daemon that is still starting or is wedged; it retries for a few seconds, then fails with a pointer to `daemon stop`.

`--no-spawn` (or `MONOPLAN_NO_SPAWN=1`) turns a missing daemon into an error, for scripts and CI. Like `-w` it is a root-level flag, given before the verb.

Every connection starts with a hello carrying a build id (package version plus the executable's mtime). A daemon from a different build is asked to shut down and restarted from the client's executable, so a rebuilt CLI never talks to a stale daemon.

### Daemon behaviour

- Boots every doc in `secrets.toml` (`sync::Engine` holds one replica per doc, each under the peer id stored on its `docs` row; a doc with no local rows yet boots empty and is filled by its first pull) and opens each on the one WebSocket; inbound frames are routed by `server_frame_doc_id`. A `DocClosed` on a non-Home doc forgets it: replica dropped, its `secrets.toml` entry and local rows deleted, no reconnect. On Home it stays a fatal replica error (the server refused the account's own doc). The IPC `Doc` request names the workspace (`{ workspace?, cmd }`, absent ≡ Home) and the daemon resolves it against the open docs.
- Holds the server WebSocket open; reconnects with capped exponential backoff (0.5 s to 30 s, jitter), pings every 30 s and treats a missed pong as a disconnect (laptop sleep). Connecting runs as its own task, so commands are served while it is in progress. Offline is a state: commands keep working against the local doc and ship when the socket returns. A local-only workspace is a third state: the host never starts a connect, `Sync` requests answer at once, and `SyncStatus.local_only` (absent on the wire when false) tells clients not to call the reply offline.
- Every reply carries whether the daemon is online, when it last completed an exchange (the initial pull after a connect, each push ack, and each live batch from another device applied; since 2026-11-04), whether local work is still unconfirmed (`pending`, since 2026-11-04: a replica still opening or pulling, a push in flight, or committed ops not yet pushed, on any doc; `online` alone flips at the handshake, so `online && !pending` is "synced" and `online && pending` is "syncing", the browser footer's fold), and, while offline, why the last connect failed or the socket dropped (`offline_reason`). The CLI prints `offline; last synced 3m ago` (or `offline; never synced`), with the reason in parentheses when there is one, on stderr when a command was served without a server behind it, including under `--json`, whose stdout shapes are unchanged. A reply also lists the docs whose copy on this device has forked and stopped syncing (`forked`, doc ids, absent when empty; `sync-protocol.md` §Fork check), and the CLI prints one stderr line naming them wherever the offline notice prints: export the copy (`monoplan workspace export-json`) or reset it from the server (`monoplan db clear`). A forked doc is not `pending` and does not stamp the last-synced time. The host logs each distinct reason once at `warn`; an app's in-process host writes its log to `engine.log` in its own profile dir, the file a headless daemon's stderr is appended to.
- Persists on a 1 s tick and immediately after any command that mutated, so a change is on disk before the client hears back and on the wire right after. Folds the WAL at the usual thresholds, and fully on exit.
- Exits on SIGINT/SIGTERM, on `daemon stop`, or when it notices the profile dir has been purged.
- There is no idle timeout: background sync is the point.
- `Reconnect` (since 2026-11-04) drops the socket if there is one and connects again now with the backoff reset, replying `Synced` with the status as of the drop. For a host that cannot see the network itself: the macOS app sends it on a network path change (`NWPathMonitor`) and on wake from sleep, so a socket left dead by a Wi-Fi change is replaced in about a second rather than when the next ping misses its pong. No CLI verb sends it.
- `Watch` turns a connection into a watcher: the daemon replies `Watching` and then sends `Event(Changed)` whenever the doc changes (a local command committed, remote ops applied; a burst is one event) and `Event(Sync(..))` when online/offline, `pending` or `last_synced_at` moves. Requests still work on a watching connection; replies and events are told apart by variant. The macOS menubar app (`apple/MonoplanMac`) is the first watcher, through `host::LocalClient` and the FFI rather than the socket since 2026-10-29 (`spec/mac-window-plan.md`): it re-fetches `agenda --days 0 --json` on `Changed`. No CLI verb exposes `Watch` yet.
- Not built yet: the locked state (`Unlock` over the socket when the DEK is not readable non-interactively), wake notifications. The Apple apps reach their in-process host through typed FFI calls, not the socket (`spec/swift-bindings-plan.md`).

## Local state

Single account per install. One dir under XDG paths (`~/.local/share/monoplan/` on linux, equivalents elsewhere) — `logout` wipes it, signup/login re-creates it. Two side-by-side test accounts in dev: point `MONOPLAN_DATA_DIR` at distinct roots.

- `monoplan.sqlite` — doc store (append-only `wal` + per-doc `snapshots`), the per-doc sync state (`docs.server_known_vv` / `peer_chains`, the chain head and `chain_ends`, `last_sync_at`; `local-storage.md`), and the singleton `account` row (primary-doc id, plus account/device ids + email, all three NULL for a local-only workspace). `primary_doc_id` is the id of the Home doc, used to key local snapshot storage: server-assigned at login/recover, minted locally for a local-only workspace and kept through signup. See `spec/storage.md`.
- `engine.lock` — flock held by the running daemon (never unlinked; see `spec/peer-id-plan.md` for the rules). `peer-<n>.lock` — the peer-id slot leases.
- `engine.sock` — the daemon's Unix socket (mode 0600; falls back to a hash-named socket in the temp dir when the profile path is too long for `sun_path`). `engine.log` — stderr of a detached daemon, or an app's in-process host's log in its own profile; at each engine start a file over 1 MiB is cut back to its last 256 KiB.
- `config.toml` — `{ server_url }`. Written by signup/login/recover; absent on a local-only workspace, which has no server to name. Operator-editable.
- `secrets.toml` — optional `device_token` plus one `[docs."<doc_id>"] dek_hex = "…"` table per doc this install can open, in cleartext (mode 0600). The DEK is a doc key (`encryption.md`): login/recover store one entry per membership (the primary's unwrapped with the password or recovery KEK, the rest with the primary's DEK — the Home DEK); a local-only workspace holds its one minted doc; `monoplan auth password` re-wraps only the primary entry, since every other server-side wrap is under the Home DEK. Its presence is the "profile exists" marker (`Profile::active`), and the token the "has an account" one (`Secrets::has_account`): server-backed verbs fail with `ConfigError::NoAccount` without it. This is the **file store**: the CLI, and an Apple build that cannot use the keychain.
- `keychain.toml` — the **keychain store**'s marker, in place of `secrets.toml`: `id` (the keychain item's account name, a random uuid minted with the profile) and `has_account`. Nothing secret. It is the "profile exists" marker there.

### Secret stores (built 2026-11-16)

The same `Secrets` TOML lives in one of two places, chosen per process (`crates/engine/src/config.rs`):

- **File** (default): `secrets.toml` above. The key sits beside the ciphertext it opens, so the local encryption adds nothing over file permissions and disk encryption. The CLI is still here; `security` / `libsecret` for it are not built (an unsigned binary gets the legacy macOS keychain, whose per-item ACL prompts on every rebuild).
- **Keychain** (the iOS and macOS apps, after `monoplan-ffi::use_keychain` at launch): one generic-password item per profile in the data protection keychain (`crates/engine/src/keychain.rs`), service `app.monoplan.profile`, account = the marker's `id`, `AfterFirstUnlockThisDeviceOnly`, not synchronizable, in the app's default access group. So the keys are in no backup, not in iCloud Keychain, never restored onto another device, readable by a background sync once the device has been unlocked since boot, and unreadable by the widget or any other app. What this buys: a copy of the profile dir is ciphertext without a key. What it does not: code running as the user while the engine is up still reaches the plaintext through the engine.

Rules:

- **Availability.** The data protection keychain needs an application identifier, which only a build signed with a provisioning profile has. Every iOS build does. The Mac's default build is signed that way since 2026-11-16 (`apple/README.md` "Signing"); an ad-hoc Mac build (`MONOPLAN_SIGN=adhoc`) is not: `use_keychain` returns false and that process stays on the file store. The probe is a delete of an absent item, not a read: on macOS an unentitled read answers "no such item" like an entitled one and only writes and deletes fail with `errSecMissingEntitlement` (measured 2026-11-16).
- **Migration.** Under the keychain store a `secrets.toml` is moved on its first read: keychain item, then marker, then the file is removed, so a crash in between repeats the move.
- **Keys left behind.** A profile dir that arrives on another device (a restore, a migration to a new phone) has its marker and no item. When the keychain answers "no such item", `bootstrap::open_or_init_at` (the apps' `ensure_local_workspace`) purges the dir and bootstraps a fresh local-only workspace; the user signs in again. A keychain that cannot answer (locked before first unlock) is an error, never grounds to purge.
- **The other direction.** A file-store process that finds `keychain.toml` and no `secrets.toml` (an ad-hoc Mac build opening a profile a provisioned build wrote) fails with `ConfigError::KeychainUnavailable` and changes nothing.
- **Sign-out** deletes the item with the dir (`Profile::purge`).

Recovery code is **never** persisted by the client — shown once at signup, user records it themselves.

## Bootstrap UX

### No account
```
$ monoplan item add "first thought"
created a local workspace in ~/.local/share/monoplan; `monoplan auth signup` syncs it across devices
started monoplan daemon (pid 4242); run `monoplan daemon install` to start it at login
0193…
```

### First device
```
$ monoplan auth signup
Server: https://monoplan.example
Email: dan@example.com
Password: ********
Device name [hostname]:
  → recovery code: 12 words shown once, user must type them back to confirm
Syncing…
Done. (An existing local workspace is adopted as the account's Personal workspace; otherwise the doc is seeded fresh.)
```

### Second device
```
$ monoplan auth login
Server: https://monoplan.example
Email: dan@example.com
Password: ********
Device name [hostname]:
Syncing...
Done.
```

### Recovery
```
$ monoplan auth recover
Server: https://monoplan.example
Email: dan@example.com
Recovery code (12 words): ...
New password: ********
Device name [hostname]:
Syncing...
Done.
```

## Output

Default output: human-readable. `--json` flag on every read command emits machine-parseable JSON for tests and scripting.

Item and list ids: full uuid v7 hex (32 chars), shown verbatim and required in full when an id is passed in. The built-in list `inbox` is the one literal id, accepted wherever `<list>` is. (Earlier drafts of this spec proposed prefix matching; dropped because it adds parsing complexity for marginal ergonomic gain over shell completion / copy-paste.)
