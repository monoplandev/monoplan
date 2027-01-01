# Colours

Every colour in every client is one of these tokens. No raw hex outside the token definitions.

Names here are canonical. CSS spells them `--text-primary`, `--surface-1`; Swift `textPrimary`, `surface1`.

Status: dark is chosen; light is a first pass taken from the values the web used before. The web is on the tokens since 2026-12-18 (`js/web/src/styles.css`, not browser-checked); macOS the same day (compiled, not yet run in the app: "macOS" below); iOS is not. "Replaced" lists the web variables each token absorbed.

| Token | Dark | Light | Purpose | Replaced |
|---|---|---|---|---|
| `text_primary` | `#e1dddd` | `#1a1a1a` | Body text, titles, item rows | `--text` |
| `text_secondary` | `#97999e` | `#75777c` | Nav items, badges, icons | `--text-muted`, `--text-badge`, `--brand-text-muted`, `--segment-text`, `--check-border` |
| `text_muted` | `#64666b` | `#97999e` | Placeholders, empty states, switch off | `--text-faint`, `--text-empty`, `--text-badge-faint`, `--switch-off` |
| `surface_1` | `#121216` | `#ffffff` | App background, panels, menus, dialogs; text and knobs on a coloured fill | `--bg`, `--surface`, `--bg-elevated`, `--brand-bg`, `--bg-board-col` |
| `surface_nav` | `#131316` | `#fafafc` | Nav sidebar, settings sidebar | — |
| `surface_weekend` | `#151519` | `#fbfbfb` | Weekend columns in the week grid: barely there | — |
| `surface_lane` | `#141418` | `#fafafc` | Board lanes: as tall as the lane's cards, not the column | — |
| `surface_card` | `#1a1a1e` | `#ffffff` | Board cards | — |
| `surface_card_glass` | `#2a2a30` | `#ffffff` | Board cards under the Mac's Glass theme: opaque, in dark a cool grey a few shades brighter than the lane's tint | — |
| `surface_2` | `#212026` | `#efeff6` | Row hover, segment track, list switcher, hovered / focused inputs, badges, filled buttons | `--bg-hover`, `--bg-badge`, `--bg-badge-solid`, `--segment-track`, `--palette-select-bg` |
| `surface_active` | `#2a2932` | `#e5e7eb` | Active nav item, selected nav list, open menu trigger, highlighted menu item | `--bg-active` |
| `surface_3` | `#3a3a3f` | `#ffffff` | Raised control on `surface_2`: segment thumb, hover of a button inside a field | `--segment-thumb` |
| `border` | `#1b1c1e` | `#e5e5e5` | Lines between panes and sections, input outlines, the card's bottom line, drop gap | `--border`, `--border-surface`, `--border-input`, `--dnd-placeholder-color` |
| `border_subtle` | `#1c1c1c` | `#f2f2f2` | Dividers between rows and inside popovers, a card's outline: just perceptible | `--row-divider`, `--border-row` |
| `checkbox` | `#56565a` | `#c2c2c2` | Checkbox outline (a step darker in light and brighter in dark 2026-12-21, from `#e5e5e5` / `#464646`, where it was barely seen) | `--check-border` |
| `checkbox_hover` | `#707075` | `#999` | Checkbox outline under the pointer | — |
| `selection` | `#153699` | `#3e77ff` | Selected row or list: a full blue in both; light has inks of its own on it ("On the selection"; a truer blue 2026-12-21, from `#4f78ff`, which leaned purple) | `--dnd-select-bg`, `--dnd-select-live-bg` |
| `selection_dormant` | `#273f88` | `#688de6` | Dormant selection: a selected row in a list without the keys, `selection` a little desaturated, under the same inks | — |
| `selection_border` | `#33466e` | `#3e77ff` | Outline of a selected row | `--dnd-select-border`, `--dnd-select-live-border` |
| `selection_control` | `#52627f` | `#b4c1dc` | Checkbox outline on a selected row | — |
| `accent` | `#60a5fa` | `#2563eb` | Links, switch on, focus ring | `--link`, `--switch-on` |
| `danger` | `#f87171` | `#991b1b` | Errors, destructive actions, disconnected / forked dot | `--error-text`, `--error-bg` |
| `warning` | `#ffa04d` | `#ff8a1f` | Due today, syncing dot | `--due-today-text`, `--due-today-bg` |
| `today` | `#ff7380` | `#ff5c6c` | Today marker in calendar and minical | `--calendar-today-bg`, `--mini-today-bg` |
| `star` | `#ffe785` | same | Star fill | the star's `fill` |
| `star_border` | `#4e4e4e` | same | Star outline | the star's `stroke` |
| `highlight` | `#4d4318` | `#fff0a8` | Highlighted text in the notes (`notes-plan.md` §4) | — |
| `list_marker` | `#7c7e83` | `#8a8c91` | Bullets and numbers of list lines in the notes (`notes-plan.md` §4; a notes checkbox is `checkbox` / `checkbox_hover`, ticked `accent` under a `surface_1` tick, as a task's) | — |
| `list_red` | `#f87171` | `#e5484d` | A list icon's colour, the user's pick (`data-model.md`, ListMeta `icon`) | — |
| `list_orange` | `#fb923c` | `#f76b15` | A list icon's colour | — |
| `list_yellow` | `#facc15` | `#d9a400` | A list icon's colour | — |
| `list_green` | `#4ade80` | `#30a46c` | A list icon's colour | — |
| `list_blue` | `#60a5fa` | `#0b84f3` | A list icon's colour | — |
| `list_purple` | `#c084fc` | `#8e4ec6` | A list icon's colour | — |
| `shadow` | `0 12px 60px #00000026, 0 12px 32px -16px #0009321f` | same | Drag lift, menus, popovers, dialogs | `--dnd-drag-shadow`, every `box-shadow` |
| `scrim` | `#00000066` | same | Behind a dialog | the overlay's `rgba` |

Surfaces are fills only; lines are `border`.

A tint is a `color-mix` of a token with `transparent` (the due-today pill, the error banner), never a new value.

### On the selection

`selection` is a full blue in light as in dark (2026-12-19; light was a pale `#e6ecfa` under dark text). Dark's `#153699` takes the theme's own inks. Light's `#3e77ff` is too bright for either theme's (the dark `text_secondary` is at 1.4:1 on it), so what sits on it has a third value:

- `text_primary`, `accent`: `#ffffff`
- `surface_1` (the tick on a done box, which is `accent`): `#3e77ff`
- `text_secondary`: `#e3eaff`
- `text_muted`, `selection_control`, `checkbox`, `checkbox_hover`: `#cdd8ff`
- `danger`: `#ffe0e0`
- `warning`: `#ffe6cc`
- `list_red` to `list_purple`: `text_secondary`'s, `#e3eaff`, so a list's icon is drawn as its name is (web 2026-12-22, not browser-checked). On the Mac the search and move panels' highlighted row drops the list's colour in dark as in light and draws the icon in the row's own ink, `text_primary`'s (`ListGlyph` under the `onSelection` environment value, 2026-12-24, compiled and not yet run in the app)

(A list, not a table: `ColorTokenTests` reads every table row here as a token.)

Every other token keeps its value. A selection whose list has lost the keys is dormant: `selection_dormant`, a blue still, keeping the on-selection inks (its own value under them is its light one), on the Mac and the web alike (decided 2026-12-20: the web dropped to `surface_active`, a grey that read as another state, and now follows the Mac; not browser-checked). The nav's lists are the exception in both: their selection is `surface_active`, the active nav item's fill, focused or not, under the theme's own inks (web 2026-12-20, not browser-checked). Where the text over the fill cannot be re-inked (a nav row lit as a drop target) light takes `selection` at 0.14 as a wash instead and dark the fill whole.

On the web a light-only block of `styles.css` re-points these on a selected `.dnd-item` but the nav's (its drag clones on `<body>` included), a selected Calendar row, and the mini calendar's chosen day. Not browser-checked.

### Tint

macOS only (2026-12-29, on trial): a hue laid over the tokens, picked on a slider in Settings › Appearance and kept per Mac (`tint`). The table above is Light cool, the default, but for dark's surfaces and lines, which it has a little lighter (the table's own read too dark). The values under the tints are worked out from the table's, not listed: `ColorToken.value(_:tint:)` in the Kit's `Tint.swift` keeps a token's lightness and gives it another hue in OKLab. In the slider's order:

- Light cool: the table, dark's surfaces and lines a little lighter.
- Dim cool: the same accent. In dark the table; in light darker surfaces and lines, and the greys darker with them. The Glass wash is darker in both.
- Blue: the same accent; surfaces and lines plainly blue, lighter in dark and well down from white in light, which holds no colour.
- Green, a teal: `accent` and the `selection` tokens take the hue, the greys some of it, `text_primary` a trace; surfaces, lines and the Glass wash are washed with it as strongly as Blue's are with blue, but for the Glass wash in dark, which takes less: sRGB has little teal that dark.
- Shampoo, a pastel pink (`#ffcff1`): `accent`, the `selection` tokens and the inks as Green's; surfaces, lines and the Glass wash are Light cool's in light and dark, untinted, but for the shaded areas (the nav's row shown and hovered, the item panel's fields): the other tints show through those from the ground, so Shampoo gives them its pink, on Paper in `surface_2` and `surface_active`, on Glass as the ink they are a tint of, in `text_primary`'s place (`TintPreference.shadeInk`). Shampoo's own colour is `selection` in light and dark, and dark's `accent`; light's `accent` is a deeper one of the hue. What sits on its selection, dormant too, is dark in both appearances: a dark app marks its selected rows with vibrant light then, as a light one does with vibrant dark (`NSAppearance.onSelection(dark:)`).

The two neutral tints, Light cool and Dim cool, take the accent colour picked in System Settings (2026-12-29, not yet run in the app): `accent`, the `selection` tokens and the pale inks on the selection turn from the table's blue to its hue, as bright as the blue was (WCAG luminance, so every contrast holds; Yellow is a dark gold for it), a grey for Graphite. Under Multicolour, or a blue, the table's own blue stays: `NSColor.controlAccentColor` gives one blue for both, so the two are not told apart and need not be. Followed live (`NSColor.systemColorsDidChangeNotification`). Blue, Green and Shampoo are colours of their own and ignore it (`TintPreference.takesSystemAccent`).

The raised surfaces (`surface_card`, `surface_card_glass`, `surface_3`) stay lighter than the page, so nearly untinted. What means something by its colour is never tinted: `danger`, `warning`, `today`, the star, `highlight`, the lists' colours. The Glass theme's wash has a value of its own per tint (`TintPreference.glassWash`), stronger than the surfaces' since the material shows through it. The system's controls keep the system's accent.

Glass is a tint of `surface_1` over a blurred backdrop: the item pane floating over the content on a narrow web window (2026-12-18, not browser-checked).

Outside the tokens: avatar colours (`Avatar.tsx`, a person's pick, not theme), the `theme-color` meta and manifest (static, light `surface_1`), and whatever `@primavera-ui/cal` paints beyond its `--cal-bg` / `--cal-weekend-bg` inputs.

## macOS

The values are in the Kit's `ColorToken` / `ShadowToken` (Foundation only, so iOS can take them later), and `ColorTokenTests` reads the table above and fails when the two differ. `Tokens.swift` in the app turns them into `NSColor.textPrimary` and SwiftUI's `.textPrimary`, each following the appearance it is drawn under. `PaneColor` is gone but for the nav's ink and its rows' fills.

Where the Mac had no rule of its own it takes the web's:

- Nav rows read in `text_primary` in light and `text_secondary` in dark, the selected row in `text_primary`, counts in `text_muted`. On the Mac a row's icon (a list's with no colour of its own, and a parent's caret) is a step quieter than its label: `text_secondary`, `text_muted` under Paper in dark and in any window that is not key; the selected row's is `text_primary`, as its label (2026-12-29, not yet run in the app). In a window that is not key the labels step down once (`text_secondary` in light, `text_muted` in dark); the web has no such state. Under the Glass theme the rows read in `text_primary` in dark as well, and `text_secondary` in a window that is not key (2026-12-19, not yet run).
- A selected row is `selection` while its list has the keys, `selection_dormant` once it does not (2026-12-19, not yet run; `surface_active` before, a grey that read as another state): the fill alone, with no outline (dropped 2026-12-19, not yet run; the web's rows keep theirs, so `selection_border` is the web's only), in the lists, the Calendar's rows, board cards and nav rows alike, and the search panel's highlighted row (2026-12-19, not yet run; SwiftUI, so it asks for each ink's on-selection value through `Color.ink` and the `onSelection` environment value, having no appearance to set). In light the row and everything in it take the on-selection values ("On the selection"): `ColorToken.onSelection`, given by a token drawn under `NSAppearance.onSelection`, which the row is set to by `DndListView.lightSelectionAppearance` and by the Calendar's `RowView`. AppKit has no custom appearances and tells only four apart by name (the high-contrast ones resolve to plain aqua and dark aqua), so the marker is vibrant dark, which reaches hosted SwiftUI too. It counts only while the app draws light: a dark app meets vibrant dark inside every effect view (the search panel), and needs no marker. The nav's lists opt out, their selection being a neutral fill. 2026-12-19: the rule rendered offscreen (light: white ink on the selected row, dark: unchanged), not yet run in the app.
- A right-clicked row is outlined in `accent`, over a wash of `selection` at 0.1 in its own ground, while its menu is up, only when it is outside the selection; on a selected row the menu acts on the whole selection, which stays `selection`, not `selection_dormant`, though the menu has the keys (web 2026-12-20, not browser-checked; macOS the same day in `DndListView` and the Calendar's `RowView`, compiled and not yet run in the app). The Mac sidebar's lists keep the outline on a selected row and have no wash, as the web's nav: their menu is the one list's (`DndListView.menuActsOnSelection`).
- A nav row under the pointer is `surface_2`, the row shown `surface_active`. Under the Glass theme both are tints of `text_primary` instead (0.07 and 0.14; `PaneColor.navHover` / `navSelected`): an opaque surface a step from `surface_nav` is lost on the glass, and the tint is neutral where the surfaces lean blue, darker than the glass in light and lighter in dark. Built 2026-12-19, compiled and not yet run in the app.
- A highlighted row in a field's menu is `surface_active` with its text unchanged; in the search and move panels it is `selection` (above), and in the notes' `/` menu too (2026-12-24, compiled and not yet run: `surface_active` was lost on the menu's material), its icon and the icon's square in `text_secondary`'s on-selection ink.
- A hovered field is `surface_2`; a field with the keyboard takes no fill for it (2026-12-24: the item's title and the row a new item is typed in were filled while focused, and the system's text selection did not read over the fill; dropped on the web and the Mac, not yet run in either). The small disc behind a hovered "x" or "…" is `text_primary` at a tenth, a tint, since it sits on the sidebar and on `surface_2` alike.
- The mini calendar's selected day is `selection` with `text_primary`, its on-selection value in light (`NSColor.onSelection`); today is `text_primary` with `surface_1` (black in light, white in dark; web 2026-12-28, macOS 2027-01-02). On the web a day under the pointer is `text_primary` at 0.14, a tint, so it shows over the range's band and today's week's (2026-12-29, not browser-checked).
- Under the Paper theme (the default until 2026-12-19, when Glass took its place; "Classic" until the same day) the sidebar is `surface_1`, not the web nav's `surface_nav`: the sidebar, the list and the item panel are one ground, told apart by the lines between them alone. `surface_nav` is then the web's only. Run in the app by the user 2026-12-19.
- Under the Glass theme (the default since 2026-12-19, first in the picker; "Liquid Glass" until that day) the three panes are one see-through surface: each pane's ground is the system's sidebar material blended with what is behind the window (`PaneGround`), none is `surface_1`, though a wash of it lies over the material across the whole window (`PaneColor.glassWash`: `surface_1` at 0.5 in light, white; `surface_2` at 0.7 in dark, a dark cool grey where `surface_1` read as black), so what is behind the window comes through quietened, and the sidebar is a plain pane, not the system's floating glass sidebar item. Glass has lines of its own, each a tint of one of the text's inks, so darker than the ground in light and brighter than it in dark whatever is behind the window; Paper keeps the tokens. One line colour (`PaneColor.glassDivider`), `text_muted` at 0.16, past `text_secondary` towards the ground so it is quieter than any text: the lines between the panes (each divider covered by a strip of the panes' material with the line on it, `GlassDividerView`, so the tint lands on the same ground as inside a pane and reads the same), and in `border_subtle`'s place a hairline between rows or across the item's panel (`PaneColor.rule`); a board lane `text_primary` at 0.03 in light and 0.05 in dark (`PaneColor.lane`; 0.03 in both till 2026-12-19), a step darker than the ground in light and brighter in dark, a board card `surface_card_glass` (2026-12-19: opaque, in dark a cool grey a few shades brighter than the lane where `surface_card` was darker than it; a neutral grey read green beside a ground a pink wallpaper tints), with no outline and a small shadow under it instead (`ShadowToken.card`: 1 pt down, blur 4, black at 0.08, at 0.25 in dark), the shading under a hovered or focused field, a hovered control or a lit row on a pane `text_primary` at 0.1 in `surface_2`'s place (`PaneColor.shade`; `surface_2` is heavy on the ground in light and is the wash's own colour in dark), an open checkbox's outline 0.45 and 0.65 under the pointer in `checkbox` / `checkbox_hover`'s (`PaneColor.checkbox`). Run in the app by the user 2026-12-19.
- The line between the window's panes is `border` in dark and `border_subtle` in light, where `border` read stark beside the sidebar (2026-12-19).
- The drop gap (where dragged rows would land, in lists, the sidebar and the board) is `text_primary` at 0.12 under both themes, in `border`'s place (`PaneColor.dropGap`; 2027-01-02, not yet run in the app): darker than the ground in light and brighter in dark, where `border` was lost on Glass in light and darker than the ground in dark. On Paper in light it looks as `border` did. The web keeps `border`.
- A board card is `surface_card`, outlined in `border_subtle` with its bottom line in `border`.
- `shadow` is both layers under a drag (`DndShadow`); under a field's menu SwiftUI has no spread, so the second layer is cast from the whole shape.

Left to the system, so outside the tokens: the tray menu, window chrome and the toolbar's glass, the search panel's material, the item panel's date popover (`DateField`, 2026-12-19, compiled and not yet run in the app; its lit offer is `text_primary` at 0.1, `PaneColor.glassShade`), the item panel's place, time, time-zone and list-picker lists (the system's text suggestions on macOS 15 on, `PlaceSuggestions` / `TimeSuggestions` / `ZoneSuggestions` / `ListSuggestions`, 2026-12-19, the time lists compiled and not yet run; the time, zone and list-picker lists before that are still ours, on `surface_1`; the place list before that the popover material under `FloatingList`, its lit row `text_primary` at 0.1, `PaneColor.glassShade`), the Glass theme's material, the Settings form's controls and its sections' fill (its backdrop is hidden, so the panes sit on the main window's ground, `surface_1` or the Glass material by the theme, 2026-12-28, not yet run), alerts, and the accent the system's controls draw themselves in (switches, focus rings, text selection). Text the app sets in those places is on the tokens. The system lights the chosen row of its text suggestions in its accent, a full blue, and marks the row with `backgroundProminence`; the place list's rows take the on-selection inks there (`CandidateLabel`, 2026-12-24, the mark probed in a scratch window, the rows not yet run in the app; the time, time-zone and list-picker lists do not yet). Avatars are outside, as on the web.
