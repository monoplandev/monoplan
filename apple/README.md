# Monoplan on Apple

The Rust↔Swift FFI boundary for the Apple clients. What crosses it is
the profile's lifecycle (`login` / `signup` / `logout`, the bodies of
the CLI commands) and `Engine`, the daemon loop embedded in the app's
process (`spec/daemon-plan.md`, amended 2026-10-27), which both apps
drive through typed calls returning generated records and follow with
`Engine.observe` ([`spec/swift-bindings-plan.md`](../spec/swift-bindings-plan.md),
built 2026-11-14). Neither app opens a socket, encodes
a request or decodes JSON from the engine, and neither engine serves
one: each app's profile is its own, never the CLI's (amended
2026-11-15).
Both are native: `apple/MonoplanIOS` (2026-11-05) and, since
2026-11-14, the Mac app's window, which replaced the webview of
[`spec/mac-window-plan.md`](../spec/mac-window-plan.md). The surface
that webview and the first tray used (`Engine.request`, `watch`,
`subscribe`, `import`, `session`) was removed on 2026-11-14 with the
mirror behind it (the bindings plan's phase 5). The offline `MonoplanStore` prototype from
[`spec/swift-ffi-plan.md`](../spec/swift-ffi-plan.md) was removed on
2026-10-27; that plan is kept for the build pipeline it set up.

## Layering

```
monoplan-ffi (Rust staticlib)          crates/ffi — uniffi over the engine crate's host loop: Engine (start, shutdown, is_running, device_token; typed: one method per `monoplan_api` function, plus sync, reconnect, account, workspaces, create_workspace, delete_workspace, observe), login, signup, account_exists, logout, ensure_local_workspace, matches_name, build_id
   → MonoplanCoreFFI.xcframework        static libs (macOS/iOS, iOS-sim opt-in) + C headers
      → MonoplanCore (SwiftPM)          generated Swift bindings + a thin facade
         → MonoplanNotes (SwiftPM)       how the notes' Markdown is drawn, for both apps
         → MonoplanMac, MonoplanIOS      consume MonoplanCore, MonoplanNotes (and MonoplanMac's Kit product) as local packages
```

## Public API only

Both apps use only documented, public Apple API (decided 2026-11-15):
App Store review scans binaries for private class and selector names,
and private hooks break silently across OS releases. No
`NSClassFromString` / `NSSelectorFromString` on undocumented names, no
`value(forKey:)` on undocumented keys, no swizzling, no patching
SwiftUI's or AppKit's internal classes. This is why list selections use
the system's accent highlight, and why `WhenPhrase` tells a typed noon
from the detector's all-day placeholder by the phrase's own words.

## Prerequisites

- **Rust** with the Apple targets (the build script adds them for you):
  `aarch64-apple-darwin`, `aarch64-apple-ios`, `aarch64-apple-ios-sim`.
- **Full Xcode** (not just the Command Line Tools). `-create-xcframework` and
  `swift test`'s `XCTest` both need it. If `xcode-select -p` points at
  `CommandLineTools`, either `sudo xcode-select -s /Applications/Xcode.app` once,
  or prefix commands with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.
  (`build-xcframework.sh` already falls back to `/Applications/Xcode.app` on its own.)

## The two commands

```sh
# 1. Build the XCFramework + generated Swift bindings from the Rust crate.
bun run build:apple            # == apple/build-xcframework.sh (macOS + iOS device, the quick `apple-dev` profile)
bun run build:apple mac        # the macOS slice alone
bun run build:apple sim        # plus the iOS simulator slice, for `bun run ios` or iOS previews
bun run build:apple release    # the release profile (thin LTO, slow): what `mac:app` / `mac:install` run first; by hand before an iOS archive

# 2. Run the SwiftPM tests (the embedded engine's start-up refusals, no server needed).
swift test --package-path apple/MonoplanCore
# on a CLT-default machine:
# DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path apple/MonoplanCore
```

`build:apple` is the **single** way to produce the two build outputs, both
gitignored:

- `apple/MonoplanCore/MonoplanCoreFFI.xcframework` — the static libs + headers.
- `apple/MonoplanCore/Sources/MonoplanCore/Generated/` — the uniffi Swift bindings,
  one file per Rust crate that defines exported types: `monoplan_ffi.swift`
  (`Engine` and its methods) and `monoplan_api.swift` (the records the typed
  calls return: `Item`, `ItemInfo`, `ListInfo`, `AgendaGroup`, `StarredItem`,
  `FindHit`, `BinEntry`, `LocatedItem`, `PlaceSuggestion`, ...).

From Swift: `EngineCalls(engine)` and
`try await calls.run { try $0.items(workspace: nil, list: "inbox", includeDone: false) }`
(or `calls.run({ ... }) { result in ... }`, the result on the main queue,
for a caller that is not async);
`engine.observe(onChanged:onSync:onStopped:)` for the change and sync
events. Both apps use nothing else: an `EngineController` that follows
the engine through `observe` and hands out its `EngineCalls`.

Run it before `swift build` / `swift test` on a fresh checkout — the package
won't compile without those outputs present.

## MonoplanMac — the menubar app

`apple/MonoplanMac/` is a SwiftPM package: the macOS status-item app,
which runs its own engine on its own profile (`spec/daemon-plan.md`,
amendments 2026-10-27 and 2026-11-15). One process: it runs the Rust engine loop
in-process (`Engine` from `MonoplanCore`, the same loop as `monoplan
daemon`) on a background thread, and its tray and window call that
engine's typed methods (`EngineCalls`), never the socket. The tray
reads `Engine.agenda(days: 0)` and `Engine.inbox` again whenever
the engine reports a change, once a minute, and when the menu opens.
The menu shows Today's rows (time, title, "in 2h 15m" / "now" / "due
today" / "overdue"; an open event leads with the Calendar's event
pill), an Inbox section, there only while the Inbox has items, with the
first five rows of the Inbox as the window shows it (its workspace
filter and order) and an "N more…" row for the rest, an
offline notice when there is no server, "Open Monoplan" (the window,
below), "Settings…" and "Quit Monoplan" (which stops the engine:
persist, fold, release the profile). Both reads span every open
workspace. An Overdue or Today row opens the window on Upcoming with
the item picked (2026-12-24, not yet run), an Inbox row on the Inbox. The rows
are rendered in `Sources/MonoplanMac/TrayMenu.swift`. A task's row leads
with a small outlined squircle, an event's with the event pill. In the moon's place, behind an
event pill (2026-12-24, not yet run in the app), the
menu bar names today's open timed event that is under way, or one
starting within five minutes ("Standup · in 3m"), which wins over one
under way ("Standup · now"; `NowEvent`; Settings › General "Show the current event in
the menu bar", this Mac only, on by default). A timer set for the
title's next change keeps it exact between reads.

Engine rules (`Sources/MonoplanMac/EngineController.swift`): the engine
runs whenever the app does, on the app's own profile
(`~/Library/Application Support/app.monoplan.mac`, `ProfileLocation`),
and serves no socket (`spec/daemon-plan.md`, amended 2026-11-15).
Whenever there is no engine the app starts one, follows it with
`Engine.observe` and reports its state (`EngineState`: running with the
sync state, or not and why). Sign in, sign up and sign out stop the
engine first, rewrite the profile, and start the next one. "Busy"
(another copy of the app, or an engine still starting) is waited out:
the menu says "profile in use" and the start is retried, backing off to
ten seconds. The CLI is a separate install with its own profile: on the
same Mac it is another device of the account, and the two meet only
through the server.

Targets: `MonoplanMacKit` (Foundation-only helpers: `ProfileLocation`,
`WhenPhrase`, the widget's agenda snapshot, the device API requests,
launch / appearance preferences; no MonoplanCore dependency,
because the iOS widget links it and must not link the engine), the
`MonoplanMac` executable (AppKit and SwiftUI: the engine controller,
the tray, the window, Settings) and `MonoplanCore` (the prebuilt
XCFramework). Two test targets: `MonoplanMacKitTests`, and
`MonoplanMacTests` for the executable's pure code (the tray's rows),
which links MonoplanCore and so needs `build:apple` run first.

### The window

`Sources/MonoplanMac/MainWindow.swift`, per
[`spec/swift-bindings-plan.md`](../spec/swift-bindings-plan.md) "The
macOS window": native SwiftUI over the typed calls, and for now
deliberately a debug screen. The chrome is AppKit
(`Sources/MonoplanMac/MainSplit.swift`): a split view controller of
sidebar, list and the item's panel as inspector under one unified
toolbar, whose tracking separators keep the panel's controls (close,
status, star) over the panel; the window's title is the name of what is
listed. A sidebar shaped as the web nav
is (the lenses Starred, Calendar and Done on top, then one group per open workspace, Personal
first; each a heading that folds its group, the fold kept in
`UserDefaults`, over Inbox and the active lists; Starred and each Inbox always carry
their open count, the lists theirs when the
General pane's "Show list counts in sidebar" is on (off by default),
`Engine.lists` once per workspace), the Calendar (`Engine.agenda` over
every workspace: the days gone by a year back, Today, then every day
ahead, empty ones too, for two weeks and on to the last day with rows
(only those with rows under the filter's "Hide Empty Days"), rows with
a tick; it opens on Today's header and the
toolbar's "Today" comes back to it, in an AppKit table,
`AgendaTable.swift`, 2026-11-17, because a SwiftUI `List` cannot be
opened part-way down reliably; a row drags onto another day to
reschedule it, 2026-11-23, `spec/calendar-plan.md` "Drag to
reschedule"; a tray row for an event opens it), Starred
(`Engine.starred`, with a tick and a star that takes the row out), Done
(`Engine.doneEverywhere`, every workspace's closed items, Done and
Cancelled as on the web, merged newest first in Rust,
all of them read at once since 2026-12-16 (the list mounts only the
rows in sight), the tick putting a row back; while it is shown the
toolbar has a filter button, 2026-11-16, `DoneFilter.swift`: a popover
of checkboxes for Workspaces and Lists with a search box, the iOS
sheet's rules and `monoplan_api::done::DoneFilter`, device-local in
`UserDefaults`, narrowed by `MainWindowModel.doneFilter`; the button's
glyph is filled while any check is in effect), and the selected list's
open items (`Engine.items`) with a tick (`Engine.setDone`) and a field
that adds one (`Engine.addItem`). Everything shown is read in one turn
of the call queue, again on every change the engine reports, on a new
engine, and after each of its own writes; nothing is optimistic. A row
of a list or a lens can be selected, which opens the item's panel at
the right of the window (`ItemPanel.swift`, `Engine.item` in the same
read): the iOS item page top to bottom (status, title, list, planned
date, place with its map, notes, activity), read only but
for its tick and its star (`Engine.setStarred`); the cross, Escape, a
click on no row or a move to another list closes it. No board, no drag
and drop, no item editing: those come from sharing views with iOS. Monoplan › New Workspace… asks for a name and has the
engine create and open the doc (`Engine.createWorkspace`).

While the window is open the app is a regular app (Dock icon, a main
menu whose Edit items route ⌘Z / ⌘C / ⌘V to the focused text field);
closed, it goes back to a bare status item. Clicking the Dock icon or
launching the app again reopens it. Settings › General "Open window at
launch" (on by default) opens it with the app.

```sh
bun run build:apple                                   # once, and after core changes: the XCFramework the app links
bun run mac                                           # build Monoplan.app (debug) and run the binary inside it
MONOPLAN_SIGN=adhoc bun run mac                       # the same without a signing team (keys stay in secrets.toml; see Signing)
bun run mac:app                                       # build Monoplan.app (release) and `open` it
bun run mac:install                                   # build release, quit a running Monoplan, install to /Applications (`-d ~/Applications`, `--no-open`) and launch
swift test --package-path apple/MonoplanMac           # Kit and tray-row tests, no engine started
MONOPLAN_APP_DATA_DIR=dev bun run mac                 # a different profile, beside the default one in the container (the app ignores the CLI's MONOPLAN_DATA_DIR)
MONOPLAN_MAC_DEBUG=1 bun run mac                      # log state and rows to stderr
```

The app is sandboxed in every build (`Monoplan.entitlements`: App
Sandbox plus outgoing network, signed in by the Xcode target), so its
Application Support is the container's:
`~/Library/Containers/app.monoplan.mac/Data/Library/Application Support/app.monoplan.mac`
is the profile. A relative `MONOPLAN_APP_DATA_DIR` lands beside it; an
absolute one outside the container is refused by the sandbox. On the
first sandboxed launch `container-migration.plist` moves a profile an
earlier unsandboxed build left at `~/Library/Application Support/app.monoplan.mac`
into the container.

The profile's keys (the DEKs and the device token) belong in the
keychain, not in `secrets.toml` beside the data (`spec/cli.md` "Secret
stores"): both apps call `MonoplanCore.useKeychain()` when their
`EngineController` is made, and a profile still on the file is moved
on its first read. That needs a build signed with a provisioning
profile, which every iOS build is and the Mac's default build is (see
Signing, below). An ad-hoc Mac build has no application identifier, so
`useKeychain()` is false, one `NSLog` line says so and its keys stay
in `secrets.toml`.

The in-app engine logs to `engine.log` in the profile dir (the
container path above by default; `RUST_LOG`
overrides the `info` level): connect failures and drops land there
once per distinct reason, and the same reason shows on the Settings
Sync row and in `monoplan daemon status` ("offline; never synced
(connect failed: …)"). The app's own `NSLog` lines go to the unified
log: `log show --predicate 'process == "MonoplanMac"' --last 1h`.

The app is built by `apple/MonoplanMac/Monoplan.xcodeproj` (since
2026-11-16; before that `build-app.sh` assembled the bundle by hand
around a `swift build` binary). One target, `Monoplan`, in the iOS
project's shape: its sources are the file-system-synchronized folder
`Sources/MonoplanMac` (a new Swift file needs no project edit), and it
links `MonoplanCore` and `MonoplanMacKit` from the two local packages.
The target carries what the script used to write: the Info.plist
(`app.monoplan.mac`, `LSUIElement`; generated from build settings,
plus `Info.plist` for the one key that cannot be), the sandbox
entitlements, the container migration plist, the String Catalog and
the app icon. The executable inside `Monoplan.app` is still
`MonoplanMac`, so the process name, Login Items and log predicates are
unchanged. The icon is the Icon Composer document `apple/icon.icon`,
compiled into `Assets.car` (the layered icon macOS 26 renders) and
`icon.icns` (the flat fallback for macOS 14 and 15). Edit the icon in
Icon Composer and rebuild; the iOS project references the same
document (below), nothing else does. The menu bar glyph is separate: a
template image drawn in `main.swift`.

`apple/MonoplanMac/build-app.sh` wraps `xcodebuild` for the command
line: it passes the version from the workspace `Cargo.toml` and the
commit for the Settings Build row, runs `build-xcframework.sh` (with `release` for
a release build, always; otherwise only when the XCFramework is
missing), runs `check-strings.ts`, and copies the
product to `apple/MonoplanMac/.build/Monoplan.app` (gitignored; derived
data is `.build/xcode`, with `build.log` beside it). `bun run mac`
runs the binary inside that bundle, so stderr stays on the terminal. A
build started from Xcode skips the version, the commit (Settings hides
the Build row) and the strings check.

`Package.swift` still declares the `MonoplanMac` executable over the
same sources, for `swift test` only: `MonoplanMacTests` covers the
tray's rows and needs a module to import. Nothing ships from it.

**Signing.** The target signs automatically for the project's team
(`DEVELOPMENT_TEAM` in the project; the environment variable overrides
it in `build-app.sh`). The first build needs that team's account under
Xcode › Settings › Accounts: Xcode, or `xcodebuild
-allowProvisioningUpdates` from the script, registers `app.monoplan.mac`
and this Mac with the team and makes the development profile, which it
renews on its own. The profile is there because `Monoplan.entitlements`
claims a keychain access group: a Mac app with no restricted
entitlement is signed with the certificate alone, no profile, and
would be refused by the keychain like an ad-hoc build (found
2026-11-16; `build-app.sh` warns when a team build comes out without
`embedded.provisionprofile`). A build signed that way has an application
identifier, so it keeps its keys in the keychain, and its identity is
stable across rebuilds (Login Items and privacy grants stop being
asked again). `MONOPLAN_SIGN=adhoc` builds "Sign to Run Locally"
instead: no team, account or profile, still sandboxed, keys in
`secrets.toml`, and `Monoplan-adhoc.entitlements` (the same minus the
keychain group, which macOS kills an unprovisioned app for claiming). The two cannot share a profile once the signed build
has moved the keys: the ad-hoc one fails with a message and changes
nothing, so run it on `MONOPLAN_APP_DATA_DIR=dev`. App Store and
Developer ID distribution (archive, notarisation) are not set up.

No account is needed: with no profile the app seeds the CLI's
local-only workspace (`monoplan-ffi::ensure_local_workspace`) and
runs it; the window shows it like any other.
Settings is a toolbar of five panes over the selected one (an
`NSTabViewController`, `SettingsWindow.swift`), the window one flat
surface with no bar behind the toolbar, on the main window's own
ground, so Glass or Paper shows there as it is picked (2026-12-28,
`PaneGround`; a sidebar layout was tried and dropped 2026-12-16). General, what the app does: the menu bar event, the
done sound and the reminder, then under "Start up" the two launch
toggles, "Open at login" (`SMAppService.mainApp`, which lists the app
under System Settings › Login Items; works only from an .app bundle)
and "Open window at launch". Appearance: light / dark,
the theme, and under "Sidebar" what the sidebar shows: list counts,
Assigned, Files (all off by default). Account: server, status ("Local
workspace (no account)" until there is one), sync, Sign In / Sign Out
and Delete Account. Devices: the account's devices over the server API
(rename, revoke), with the engine's device token. Advanced: the engine,
the build, the profile and its size.
Sign In opens the account window (`Onboarding.swift`, 2026-11-19), its
own window of steps and no longer a sheet over Settings: a welcome
offering the two paths, the form (email, password), then for a new
account the recovery code and a closing page that opens the main
window. The server (default `https://alpha.monoplan.app`) is behind the
gear in the window's corner and serves both paths; the device name is
not asked, it is the Mac's own name. Sign In runs
`monoplan-ffi::login`, the same body as `monoplan auth login`, and
replaces the local workspace (the form says so); Create Account runs
`monoplan-ffi::signup`, the same body as `monoplan auth signup`, adopts
the local workspace as the account's Home doc, and shows the recovery
code once. The tray and the main window's toolbar show "Sign In" while
there is no account, and open the same window. Sign
Out is confirmed and runs `monoplan-ffi::logout`, the same as
`monoplan auth logout`: it stops the in-app engine, revokes this device on
the server (best-effort; an unreachable server does not block it) and wipes
the profile,
and a fresh local workspace takes its place.
Advanced: the
Engine row (running, or why not), the Build row (package version, then
the short commit `build-app.sh` baked into Info.plist, "+" if the tree
was dirty) and
the profile path with a Reveal button.

### Localisation

The app follows the system language, as a Mac app should: no language
picker. `apple/MonoplanMac/Localizable.xcstrings` is a String Catalog
with English keys and a Spanish translation for every UI string in both
targets, the menu's agenda notes included ("in 2h 15m", "overdue",
"Offline · last synced 3m ago"). English is the key itself, so the
catalog has no `en` entries. SwiftUI literals (`Text("Account")`,
`Button("Install")`) look the catalog up by themselves; everything else
that reaches a user (AppKit titles, model strings, error descriptions)
goes through `String(localized:)`, with `\(…)` interpolations as `%@` /
`%lld` in the key. A ternary of literals or a `String` variable does not
localize, so wrap those.

The catalog is a resource of the Xcode target, which compiles it into
`Contents/Resources/es.lproj/Localizable.strings`; a build phase adds
an empty `en.lproj`, because two localizations is what makes System
Settings › Language & Region › Applications offer the app. The target
sets `SWIFT_EMIT_LOC_STRINGS = NO`, so Xcode never rewrites the
catalog from the sources: `check-strings.ts` is the gate. In `swift
test` the lookups miss (no bundle), so the tests keep asserting the
English text.

`check-strings.ts` (run by `build-app.sh` as `check-strings.ts mac`, and
by `bun run check:strings` for every catalog: `mac`, `ios`, `widget`)
scans a target's sources for the call sites above, and for the SwiftUI
modifiers that take a literal (`.navigationTitle`, `.alert`,
`.confirmationDialog`, `.accessibilityLabel`, ...; the lists are at the
top of the script). It fails when a string is missing from the catalog,
a catalog entry is no longer used, a Spanish translation is missing, or
its placeholders differ from the English.
Adding a string means adding the key and its Spanish to the catalog in
the same change; the build will not let it drift.

Next: real views in the window, shared with iOS.

## MonoplanIOS — the native iOS surface

`apple/MonoplanIOS/` (2026-11-05) is a hand-written Xcode project (no
xcodegen on this machine; `Monoplan.xcodeproj` uses a synchronized
folder, so new files under `Monoplan/` need no project edit) with one
SwiftUI target. It is the first native client and exists to drive the
architecture, not to be used yet: sign in, create an account, sign
out, run a sync, and show what the engine reports.

The app runs the profile's engine, as the Mac app does: `EngineController`
runs `Engine` from MonoplanCore in process, follows it with
`Engine.observe` (sync state, `Changed`, its end) and hands `AppModel`
its `EngineCalls`. There is no client object or wire format between
the app and its engine (spec/swift-bindings-plan.md, phase 3): every
read and write is a typed method returning generated records. The Kit
(the `MonoplanMacKit` product of `../MonoplanMac`) is still linked for
what is not wire: `ProfileLocation`, `WhenPhrase` / `WhenSuggest`,
`Agenda.start(of:)` and the widget's `AgendaSnapshot`. Two things differ from
the Mac. The engine serves **no socket**: nothing on iOS would dial one,
and the container paths are longer than `sun_path` allows, so
`monoplan-ffi` starts the loop alone (`host::start`; the socket is the
CLI crate's), as it does on the Mac since 2026-11-15. And
the process is suspended rather than quit: on return to the
foreground the app calls `Engine.reconnect`, since the WebSocket is dead by
then (`spec/daemon-plan.md` "Mobile hosts"); there is no clean
shutdown, the engine's persist tick and the WAL cover a kill. The
missing socket also means `login` cannot stop the app's engine itself
(`host::claim` has nobody to ask, `NoHostControl`, and would wait out
its deadline), so `EngineController` shuts its engine down before
calling `login`, as it does before `logout`, and as the Mac app does
too; a rejected password costs an engine restart. `signup`
(2026-11-14) goes the same way: the shutdown persists the local-only
workspace, signup adopts it, and the sheet shows the recovery code
once.

```sh
bun run build:apple sim   # the simulator slice is opt-in
bun run ios          # build for the simulator, install, launch
bun run ios:build    # build only
apple/MonoplanIOS/build-sim.sh -d "iPhone 17 Pro" --run
xcrun simctl io booted screenshot shot.png   # Xcode 27 ships no Simulator.app
```

Needs `bun run build:apple` first. DerivedData goes to
`apple/MonoplanIOS/.build/` (gitignored). A device build needs a
signing team: set `DEVELOPMENT_TEAM` in the environment or in Xcode.

A second target, `MonoplanWidgetExtension` (2026-11-13; sources in the
synchronized folder `MonoplanWidget/`, embedded in the app), is the
home-screen Agenda widget: today's open rows, then what is next, in
the small, medium and large sizes, display only. It runs no engine
and links only the Kit. The app leaves it the agenda projection's
JSON in the container of the app group `group.app.monoplan.ios`
(`AgendaSnapshot` in the Kit; written by `AppModel.refreshAgenda`
when the read changed, with a `WidgetCenter` reload, and removed on
sign-out), so the widget is as fresh as the app's last read: a change
from another device shows once the app has been opened. That file is
item text in the clear outside the encrypted store, under iOS data
protection only. Both targets carry the app group entitlement
(`Config/*.entitlements`; the widget's `NSExtension` plist is beside
them), so a device build has to register the group with the team:
automatic signing in Xcode does it, `xcodebuild` needs
`-allowProvisioningUpdates`.

The app icon is the same `apple/icon.icon` the Mac bundle uses, added
to the project as a file reference (`../icon.icon`) in the Resources
phase with `ASSETCATALOG_COMPILER_APPICON_NAME = icon`; Xcode runs
`actool` on it as it would an asset catalog, producing the layered
icon in `Assets.car` for iOS 26 and flat `icon60x60` / `icon76x76`
PNGs for iOS 17 and 18. There is no `Assets.xcassets`; one is only
needed once the app wants named colours or images of its own.

One navigation stack rooted at Home, no tab bar (2026-11-13; the
four-tab `TabView` and `ContentView.swift` went with it): the app opens
on the index and every other page is pushed from it. A floating bar
(`BottomBar.swift`: a search field with an add button to its right,
glass on iOS 26, material before) is the stack's bottom inset, so it
shows on every page. Search (2026-11-13, `SearchView.swift`) works as
the web's Find does (`spec/search.md`): while the field has focus or
text, a page covers the stack, blank until something is typed (no
default menu here), then the built-in pages whose names match
(`matches_name` over the FFI), lists, and items, ranked across every
open workspace (`AppModel.search` → `Request.find`, i.e. `find <query>
--json`, on each keystroke and again on `Changed`). A page or list
result closes search and is pushed; an item result pushes its page
(since 2026-12-06) and the results are there again when it is left. For as long as search is up the add button is a cross that
clears the text and drops the keyboard; add itself does nothing yet.
Item rows outside the
Agenda lead with a checkbox (`ItemCheckbox.swift`: empty while open,
ticked when Done, crossed when Cancelled). Tapping it ticks an open item
or reopens a closed one into Backlog (`AppModel.setDone` →
`Request.setDone`, i.e. `item set <id> --lifecycle done|backlog`; the
hand-encoded frame is pinned by a test in `cli/src/commands/items.rs`),
after which every loaded read is fetched again at once: no optimistic
state. The first write from the iOS app. Every such row pushes the
item's page onto Home's stack (`ItemView.swift`; a sheet over its list
from 2026-11-13 until 2026-12-06, now a pushed page with a back
button, the bottom bar hidden over it, the title and the notes typed
on the page itself (`ItemTitleField`, `ItemNotesField`; no tick, a drag
puts the keyboard down) and the list, date, place and assignee pickers
sheets over the page with a cross and no tick; `HomeView` sets `openItem` and
the destination; only capture is still a sheet, `capturesItems()`, and
the item a capture becomes shows its page inside that sheet; compiled,
not yet run): the web task dialog's
content in its order (status, title, list, planned date and length,
place, notes, activity log; since 2026-12-06 only the list is always
shown: a date, a place and an assignee each have a row once set,
in that order, and under them a row of pills, "Date", "Location",
"Assign" (`ItemPillRow` in
`ItemEditorChrome.swift`), adds the ones not set, swiped sideways when
they do not fit, then notes and the activity log; the capture sheet shows the same
pills, and since 2026-12-16 every one of them works before the item
exists, as on the Mac panel: with no title typed the editor comes up
over the capture and the value picked in it makes the item, untitled
(`ensureItem` in `ItemCaptureView.swift`), and notes typed there are
held and written with it; compiled, not yet run), read through
`Request.item(id:workspace:)`, i.e. `item show <id> --json`
(`spec/cli.md` §Items; decoded by `ItemDetail.parse`), and refetched on
`Changed` while shown; its checkbox ticks too, and its list field is a
pull-down `Menu` of the workspace's lists that moves the item
(`Request.moveItem`, i.e. `item set <id> --list <list>`; since 2026-11-16
the list editor also offers every other workspace's lists, moved to
with `Engine.moveItemAcross`, `spec/sharing-plan.md` "Cross-doc
move"). Its date field
(`ItemDateField.swift`) is read on the page and edited on a page of
its own since 2026-12-07: the item's page says the date whole in one
plain row (`ItemDateDisplay`: the calendar icon, the day or
the span's two ends, the times or "All day", the zone, "Event"), and a
tap on it, or on the "Date" pill of an item with no date, pushes the
date's page (`ItemDatePage`, `navigationDestination(isPresented:)` on
whatever stack the item's page is in; opened on no date it starts on
the start day's picker and is left again if no day is picked, as it is
when the whole date is taken off). On that page
(`ItemDateEditor`: the start day, end day, start time, end time and
zone as rows of a grouped `Form`, days in one section, times and zone
in the next, then the event switch, then a lone "Clear date" button
that asks first; Home's bottom bar stays away through
`\.itemSubpage`; a tap on a row brings up that
box's picker alone as a small sheet with no title: a day's and the
zone's have their text box in the bar beside a cross and a pick is
written and closes the sheet, a time's wheel has a cross and a tick;
a sheet only picks, and a value is taken off by the cross at the end of
its row (`ClearCross`, 2026-12-07: start time and zone at once; the
days and the end time have none, the whole date going by "Clear
date").
The location is a plain row, no fill behind it (the place's name; a tap
searches for another, its cross takes the place off, asked first; the
address is under the map); its sheet is the same kind of
search (`searchHeader`), fresh each time. Compiled, not yet run. What follows describes the pickers as
first built, a whole-editor sheet): a text box it opens on,
keyboard up, that reads a typed date ("fri 3pm") with `WhenPhrase` and
offers its readings underneath (2026-11-13; `WhenPhrase.readings`: one,
or two when the phrase said only a day or only a time and the item's
date has the other half; while a date is set the box shows it, the
keyboard down, and focusing it selects the text to type over; a tap or
Return takes an offer and leaves the editor up, so "fri" can be followed by "3pm"; only the tick
and the cross close it; with nothing typed and no date set the offers are Today and
Tomorrow, which typing replaces unless the text is the start of one),
then a month calendar (`MultiDatePicker` read as a range picker: a tap
sets the day, the next tap on a later day ends the span there, up to
seven days, the one after starts over; trial, 2026-11-13), and once a
date is set its start and end time
side by side (the web's time row: the end is start + `duration`, an end
at or before the start is the next day) with Clear time under them, or
on an all-day date Add time and a Length in days, then Clear date, each pick written at once (`Request.setWhen` /
`setDuration`, i.e. `item set --when / --duration`). A date phrase in a
title ("dentist friday 8:30") raises a date suggestion (2026-11-13,
`spec/calendar-plan.md` "Typed date phrases"): the date row turns
orange, "Suggested: Friday 20 Nov at 08:30", with a tick that makes it
the date (`Request.setWhen`) and a cross that drops it
(`Request.setWhenSuggested`, i.e. `item set --when-suggested`). It is
written when a capture creates the item and when the page's title
field writes a title with a new phrase; the phrase is read by `WhenPhrase`
(MonoplanMacKit, over `NSDataDetector`) and the rule is
`WhenSuggest.edit`. Its place row
does the same (`ItemPlaceEditor.swift`): one text box, then the typed
text as a bare label, the account's known places that match
(`Request.places`, i.e. `places --json`, `spec/cli.md` §Items; nothing
leaves the device), and from three characters Apple's search
(`MKLocalSearchCompleter`, resolved to coordinates by `MKLocalSearch`;
the query goes to Apple, not E2EE, as the web's goes to Photon). A pick
is written at once (`Request.setPlace`, i.e. `item set --place
[--coords] [--address] [--new-place]`). Notes were display
only until 2026-12-03, then had an editor of their own, and since
2026-12-06 are typed where they are shown, as the Mac panel's are
(`ItemNotesField.swift`, `Engine.editNotes`; the Mac's is
`NotesField.swift`; `spec/notes-plan.md` "Native clients"); since
2026-12-22 as formatted Markdown, with a bar over the keyboard
(`NotesTextView.swift`, `NotesBar.swift`; the look is shared with the Mac
in the `apple/MonoplanNotes` package; not yet run), files as rows among it
(`NotesFiles.swift`): added from the bar or by paste, and the files they
do not name listed under them. A place
with coordinates also shows a small non-interactive MapKit map with a
pin (`PlaceMapCard`); tapping it opens the spot in Apple Maps under the
place's label. Tiles come from Apple, so this is a second non-E2EE
lookup beside Photon (`spec/place-plan.md`). There is no Inbox page of its own: Personal's Inbox is the first row of
its workspace section in Home, a list page like any other. The lens
reads are refetched on every `Changed` event, coalesced over 250 ms as
the Mac tray's agenda is. **Starred** (`StarredView.swift`) is the
Focus lens as the engine resolves it (`Request.focus(all: true)`, i.e.
`starred --all --json`, `spec/cli.md` §Focus: Home's curated order with
its cross-workspace entries resolved), each row with its list name and,
when not Personal's, its workspace; a long press and drag reorders a row
(2026-11-14: `Request.moveStarred`, i.e. `starred mv <id> --after <other>`). **Agenda** (`AgendaView.swift`) is the
engine's merged agenda (`Request.agenda(days: AppModel.agendaDays, all: true)`, i.e.
`agenda --all --json`, `spec/cli.md` §Items: every open workspace in
one placement, the Home doc's hidden-from-calendar docs left out; the
horizon is a century, so the whole future in one fetch, no paging), every
group as a section: Today, then every day ahead, empty ones too, for
two weeks and on to the last day with rows (2026-11-23, as the Mac's;
the toolbar's filter menu has "Hide Empty Days" for only the days with
rows), with the row's time, its workspace under the text when it is not
Personal's, and the duration or overdue / due-today tone; read-only
markup, nothing tappable yet. The days gone by are sections above Today
and the page opens on Today's header: the list is a UIKit collection
view (`AgendaCollection.swift`, 2026-11-17: the SwiftUI rows hosted in
its cells), because a SwiftUI `List` cannot be opened part-way down
reliably. **Home** (`HomeView.swift`,
2026-11-13) is the root and the index: first a section with the one Inbox (every workspace's, `InboxView.swift`), Starred, Agenda, Map, Done and Bin, then a section per open workspace (`Engine.workspaces`,
Personal first), each with its active lists
(the typed `Engine.lists(workspace:filter: .all)`,
one read per doc, refetched with the session on every `Changed`;
`userLists` in `TypedRows.swift` drops archived and reserved rows). A list shows its
icon (`ListGlyph`: the curated icon and colour its `icon` names, the file
glyph without one; 2026-12-21, emoji before) on its Home row, in its page's
title and on the item page, and its page's "..." menu has Choose Icon
(`ListIconPicker.swift`). A list pushes its Open
items (the typed `Engine.items`), refetched on `Changed` while
shown; a long press and drag reorders a row (2026-11-14: `onMove`,
`Engine.reorderItem`; the rows are
reordered locally first, then reread). A gear at the top right of the index opens Settings, pushed onto the same stack. **Map**
(`PlacesMapView.swift`, 2026-11-14) is the Open items that carry a
place with coordinates (`Engine.placedItems`, every open workspace), one marker per spot, under a sheet
that stays up with the page (strip, half, full; the map stays live up
to half): the items nearest first, from the phone's location
(`LocationSource`, when-in-use, used on the device only) or else the
middle of the map, with a search field; a marker narrows the list to
its spot, and a row pushes the item's page inside the sheet. Home's
bottom bar is hidden while it is up. **Done** (`DoneView.swift`) is
every open workspace's closed items across every list, newest first, one
list of the whole history under headers, Today, Yesterday, This week,
then a month each, the one being read held in the bar (`DoneRows`;
2026-12-28; before it a
section per day over a window of 50 rows that doubled on scroll):
`Engine.doneEverywhere(filter:limit:)` unlimited, one read merged in
Rust, on `ItemDndList` for its windowing, drag and picks off. A row's
second line says when it was closed (`DoneRowView.stamp`),
its list and, when not Personal's, its workspace. Its checkbox is only a
mark, drawn grey (2026-12-29, compiled and not yet run on a phone): a
stray tap reopened items; the row's menu and the item's page still do.
Read while the page is up only (`AppModel.showDone`). The bar's filter button
(2026-11-16, `DoneFilterView.swift`) opens a sheet of checkmarks, the
web Done view's filter (`js/web/src/doneFilter.ts`): Workspaces (when
more than one is open) and Lists (those of the checked workspaces, with
a search box; archived lists held back until searched for or checked),
the two ANDed and an empty facet filtering nothing. The choice is
device-local (`UserDefaults`), narrowed to what is open and exists
(`AppModel.doneFilter`) and applied in Rust (`monoplan_api::done::DoneFilter`),
so the rows and the count are the filtered ones; the button shows how
many checks are in effect. The title's count is
every item the filter admits. **Bin** (`BinView.swift`, 2026-11-14) is every open
workspace's binned items, newest binned first (`Engine.binned`, one
read merged in Rust; read with the other lenses, and Home shows its Bin row only while
something is binned; search reaches the page either way),
each row with its list, its workspace when not Personal's, and how long
ago it was binned. A row opens the item's page (Restore, Delete); a
swipe or a long press restores (`Engine.setBinned`) or deletes
(`Engine.deleteBinned`) from the list, and "Empty" deletes the lot
(`Engine.emptyBin`, per workspace with something binned). Both deletes ask first. **Files** (`FilesView.swift`, 2026-12-28; compiled,
not yet run) is every open workspace's attachments, newest first
(`Engine.files`), reached from search only; a row opens the file's page
(preview, details, the items naming it), and save, rename and delete are
in its menu (`spec/attachments.md` "Files page (iOS)"). **Settings**
(`SettingsView.swift`, 2026-11-13) holds what a person acts on: the
account (email, server, sign in / sign out), sync (the status line,
last synced) and the last error. **Debug**
(`DebugView.swift`, the original surface) is pushed from its last row
and keeps the rest: the raw `SyncState` flags (online, pending,
local-only, offline reason), `Changed` events counted as they arrive,
Sync now and Reconnect, the engine's build id and pid, the profile path, and the
session's ids (`Engine.account`, `Engine.workspaces`: account, device, open docs). Sign-in is the Mac sheet's form without
account creation or recovery; the local-only workspace a first launch
runs is replaced by the account's, as on the Mac.

Not shared yet: each app has its own `EngineController`. They are the
same shape since macOS moved onto the typed calls
(spec/swift-bindings-plan.md, phase 4) and can become a third target
beside the Kit, depending on MonoplanCore, that both apps consume; the
Kit's name (`MonoplanMacKit`) should go with it. The
reads the UI needs are on the FFI as typed calls, the ones that span
workspaces merged in Rust (`monoplan_api`); what remains of the
cross-doc layer the web client keeps in `js/web/src/sync/docs.ts`
(moving an item between workspaces) is not on the FFI yet.

### Localisation

As on the Mac (see "Localisation" under MonoplanMac): the app follows
the system language, English keys with a Spanish translation for every
UI string (2026-11-16), and `check-strings.ts` is the gate (`bun run
check:strings`, or `bun run check:strings ios widget`). Xcode does not
run it, so run it after touching UI text.

- Two catalogs, because a string is looked up in the bundle of the
  code that asks: `Monoplan/Localizable.xcstrings` for the app and
  `MonoplanWidget/Localizable.xcstrings` for the widget extension. Both
  sit in the synchronized folders, so they are target resources with no
  project edit. The Kit has no UI strings; one added there would need a
  key in every catalog that links it.
- Both targets set `SWIFT_EMIT_LOC_STRINGS = NO`, so a build in Xcode
  never rewrites a catalog from the sources.
- `InfoPlist.xcstrings` in each folder carries the Info.plist strings
  (the location permission text; the widget's display name) in English
  and Spanish. Because it has an explicit English entry it also gives
  each bundle its `en.lproj`, which the string catalog alone does not
  (English is the keys). Without one the bundle would offer Spanish
  only, and a phone set to English with Spanish second would get
  Spanish.
- SwiftUI literals localize by themselves. What does not, and is
  wrapped in `String(localized:)`: a ternary of literals, anything
  returned as a `String` (state labels, date words, error lines), and
  a literal passed to a `String` parameter of our own views
  (`FieldRow(text:)`, `EditBubble(what:)`, `editorHeader(title:)`,
  `countedTitle`, `Failure(title:)`). The checker cannot see an
  unwrapped one of the last kind: there is no call name to look for.
- Dates and durations go through `formatted(...)`, so they follow the
  locale; the words around them ("Today", "%@ at %@", "Due %@") are
  catalog keys.
- Not translated: text the engine supplies, which is English from Rust
  (error messages, an offline reason). The one engine label that is
  mapped is the name of "no list" ("Inbox" / "Calendar"), by
  `NoList.display` in `TypedRows.swift`.
