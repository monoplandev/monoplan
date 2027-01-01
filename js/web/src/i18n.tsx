import { I18nProvider as KobalteI18nProvider, useLocale } from "@kobalte/core/i18n";
import type { RepeatUnit } from "./repeat.ts";
import type { WorkflowState } from "./sync/store.ts";
import { createContext, createMemo, createSignal, useContext, type Accessor } from "solid-js";
import type { JSX } from "@solidjs/web";

/** "1st", "22nd": English only, the other languages say the number. */
const ORDINAL = new Intl.PluralRules("en", { type: "ordinal" });
const ORDINAL_ENDING: Record<string, string> = { one: "st", two: "nd", few: "rd" };
const ordinal = (n: number): string => `${n}${ORDINAL_ENDING[ORDINAL.select(n)] ?? "th"}`;

// The repeat rules' words: which weekday of a month (-1 is the last), and
// the units.
const NTH_EN: Record<number, string> = { 1: "first", 2: "second", 3: "third", 4: "fourth", [-1]: "last" };
const NTH_ES: Record<number, string> = { 1: "primer", 2: "segundo", 3: "tercer", 4: "cuarto", [-1]: "último" };
const unitEn = (unit: RepeatUnit, n: number): string => (n === 1 ? unit : `${unit}s`);
const UNITS_ES = {
  day: ["día", "días"],
  week: ["semana", "semanas"],
  month: ["mes", "meses"],
  year: ["año", "años"],
} as const;
const unitEs = (unit: RepeatUnit, n: number): string => UNITS_ES[unit][n === 1 ? 0 : 1];

export type AppLanguage = "es" | "en";

const DEFAULT_LANGUAGE: AppLanguage = "en";
const COOKIE_NAME = "locale";
const MAX_AGE = 31536000;

function cookieAttrs(maxAge: number): string {
  return `path=/;max-age=${maxAge};SameSite=Lax`;
}

// A cookie, like the theme (`theme.ts`), with `localStorage` beside it;
// the cookie wins where both exist.
function readLanguage(): AppLanguage {
  try {
    const m = document.cookie.match(/(?:^|; )locale=(es|en)/);
    if (m?.[1] === "es" || m?.[1] === "en") return m[1];
  } catch {}
  try {
    const v = localStorage.getItem(COOKIE_NAME);
    if (v === "es" || v === "en") return v;
  } catch {}
  return DEFAULT_LANGUAGE;
}

function writeLanguage(language: AppLanguage) {
  try {
    document.cookie = `${COOKIE_NAME}=${language};${cookieAttrs(MAX_AGE)}`;
  } catch {}
  try {
    localStorage.setItem(COOKIE_NAME, language);
  } catch {}
}

const fallbackLocale: Record<AppLanguage, string> = {
  es: "es-ES",
  en: "en-US",
};

// The app's language with the browser's region: the first of the
// browser's preferred locales in that language ("en-AU" for English on
// an Australian machine), so dates, times and the first day of the week
// follow where the user is. Falls back to a fixed region when the
// browser lists none in that language.
function localeFor(language: AppLanguage): string {
  try {
    const preferred = navigator.languages?.length ? navigator.languages : [navigator.language];
    for (const tag of preferred) {
      if (!tag) continue;
      const loc = new Intl.Locale(tag);
      if (loc.language === language && loc.region) return `${language}-${loc.region}`;
    }
  } catch {}
  return fallbackLocale[language];
}

export type Messages = {
  common: {
    loading: string;
    add: string;
    close: string;
    menu: string;
    copy: string;
    paste: string;
    /** Copy a shareable `#item_` / `#list_` URL (`spec/urls.md`). */
    copyLink: string;
    /** Context-menu move-to-list action (opens the move palette). */
    move: string;
    delete: string;
    restore: string;
    cancel: string;
    confirm: string;
    open: string;
  };
  auth: {
    signIn: string;
    signUp: string;
    email: string;
    password: string;
    derivingKeys: string;
    /** The one menu item that opens the auth dialog: the email typed
     *  there decides which of the two it is. */
    signInOrUp: string;
    /** Beside the read-only email on the steps after the first. */
    changeEmail: string;
    /** Create-account step: says plainly the address is not a known
     *  account, so a typo does not quietly become a signup. */
    newAccountNote: string;
    serverMissingDeviceCredential: string;
    /** Recover mode: redeem the 12-word code for a new password. */
    resetPassword: string;
    newPassword: string;
    recoveryCode: string;
    forgotPassword: string;
    backToSignIn: string;
    recoveryCodeInvalid: string;
    recoveryNotEnrolled: string;
    /** Signup: tells the user a recovery code is coming and why. */
    signupRecoveryNote: string;
    /** The show-once pane after a signup that enrolled a code. */
    recoveryTitle: string;
    recoveryIntro: string;
    recoverySaved: string;
    copied: string;
    continue: string;
    /** Pre-release warning: the body of the auth dialog's opening
     *  screen, above the email field. */
    welcome: string;
    /** Closes the auth dialog, leaving the local-only session. */
    continueWithoutAccount: string;
  };
  nav: {
    inbox: string;
    /** The sidebar's blank-space context menu, its one item: opens
     *  Settings on General, where the sidebar's switches are. */
    customiseSidebar: string;
    focus: string;
    /** The Upcoming view: every open item with a date, by day. */
    upcoming: string;
    /** The Calendar view: dated items on a week grid. */
    calendar: string;
    /** The Assigned view: every open item assigned to this account,
     *  across workspaces. */
    assigned: string;
    /** The Files page: every workspace's attachments. */
    files: string;
    done: string;
    bin: string;
    /** Context-menu action that archives a list: shelved intact,
     *  restorable from the archived section. */
    archiveList: string;
    /** Header/section indicator for an archived list. */
    archived: string;
    /** Context-menu / header action that restores an archived list. */
    unarchiveList: string;
    /** Archive confirmation (shown only when the list has open items):
     *  title with the list name and a note that its open items stay
     *  in the archived list. */
    archiveListTitle: (name: string) => string;
    archiveListKeepsOpen: (n: number) => string;
    /** Context-menu / header action that deletes a list
     *  (`spec/inbox-plan.md`); opens the delete dialog. */
    deleteList: string;
    /** Delete dialog: title with the list name, the confirm button, the
     *  note that the list's open items go to the Bin, and the note naming a
     *  shared workspace whose members will see them. */
    deleteListTitle: (name: string) => string;
    deleteListConfirm: string;
    deleteListToBin: string;
    deleteListShared: (workspace: string) => string;
    renameList: string;
    /** The caret on a list with nested lists. */
    expandList: string;
    collapseList: string;
    /** Context-menu item on a user list: opens the icon picker for its icon. */
    changeListIcon: string;
    newList: string;
    /** Text button in a workspace's nav group while it has no lists. */
    createList: string;
    /** Heading over the account's Home doc (Inbox + lists). Every other
     *  open doc gets a sibling heading carrying its own name. */
    personal: string;
    /** Heading for a doc that has no name yet. */
    untitledDoc: string;
    /** The app menu's create-doc item and the dialog it opens. */
    newDoc: string;
    /** The dialog's name field placeholder. */
    newDocName: string;
    /** The dialog's submit button. */
    createDoc: string;
    /** Context-menu rename on a non-Home doc heading. */
    renameDoc: string;
    /** Label of the "..." button on a workspace heading. */
    docMenu: string;
    /** Accessible name of the avatar row by a workspace heading: the
     *  other people who have the workspace open right now. */
    presenceGroup: string;
    /** Tooltip on one of those avatars. */
    presenceHere: (email: string) => string;
    /** Tooltip / accessible name of the shared marker by a non-Home
     *  workspace heading; the member count is null until loaded. */
    sharedWorkspace: (members: number | null) => string;
    /** "..." menu delete on a non-Home doc heading, its confirmation
     *  (named for the doc) and the failure alert. */
    deleteDoc: string;
    deleteDocConfirm: (name: string) => string;
    /** Prompt above the type-the-name field in the delete confirmation. */
    deleteDocTypeName: (name: string) => string;
    deleteDocFailed: string;
    /** "..." menu leave on a shared doc the account does not own (shown
     *  in place of delete), its confirmation, the confirm button and
     *  the failure alert. */
    leaveDoc: string;
    leaveDocConfirm: (name: string) => string;
    leaveDocAction: string;
    leaveDocFailed: string;
    createDocFailed: string;
    /** Non-Home workspace menu item opening `SharingDialog`. */
    sharing: string;
    connected: string;
    disconnected: string;
    offline: string;
    synced: string;
    syncing: string;
    /** Status label while some workspace's local copy can no longer
     *  sync (`spec/sync-protocol.md` "Fork check"). */
    forked: string;
    /** The notice under it: what happened and what the person can do. */
    forkedNotice: string;
    epochLabel: (n: string) => string;
    undo: string;
    redo: string;
    settings: string;
    website: string;
    privacy: string;
    logOut: string;
    /** Sign-out confirmation (title + body); mirrors the macOS app's alert. */
    logOutTitle: string;
    logOutConfirm: string;
    exportJson: string;
    exportFailed: string;
    importJson: string;
    /** `existing` counts items + lists matched by id and left untouched. */
    importSucceeded: (items: number, lists: number, existing: number) => string;
    importFailed: string;
  };
  workspace: {
    /** Accessible name of the task dialog's "+" chip: the menu of
     *  registers (date, place) the item does not carry yet. */
    emptyBin: string;
    /** Title of the empty-bin confirmation dialog. */
    emptyBinTitle: string;
    emptyBinConfirm: string;
    /** Placeholder on the list's trailing capture slot and on an empty
     *  draft row. */
    newItemPlaceholder: string;
    /** What stands in for the title of an item that has none. */
    untitled: string;
    emptyState: string;
    notes: string;
    /** The notes editor (spec/notes-plan.md §4): its toolbar's name,
     *  the inline styles, the link box, and the `/` menu's line types. */
    notesFormatting: string;
    notesBold: string;
    notesItalic: string;
    notesStrike: string;
    notesHighlight: string;
    notesCode: string;
    notesLink: string;
    notesLinkPlaceholder: string;
    notesHeading1: string;
    notesHeading2: string;
    notesHeading3: string;
    notesBulleted: string;
    notesNumbered: string;
    notesChecklist: string;
    /** The `/` menu's entry for a file, and a file with no name. */
    notesFile: string;
    /** Hover text on a Bin row's stamp; `when` is the full local date-time. */
    /** Status text in the task dialog header for a binned item, in place
     *  of the lifecycle picker (the bin mask hides the workflow state). */
    binnedStatus: string;
    markDone: string;
    markNotDone: string;
    /** Cancel: the closed-but-not-completed sibling of Done
     *  (`spec/data-model.md` "Lifecycle"). `reopen` is its un-done. */
    markCancelled: string;
    reopen: string;
    /** Activity section under the task-dialog notes: label and value
     *  rows (`activity` is its accessible name, not shown), the label
     *  at the start of the row and the value at its end.
     *  `activityCreatedBy` labels who added it (shared docs only, the
     *  top row), `activityCreated` the creation stamp; once closed,
     *  `activityCompleted` or `activityCancelled` labels the closing
     *  stamp and `activityElapsed` the span since creation. */
    activityCreated: string;
    activityCreatedBy: string;
    /** The task dialog's assignee control (`AssigneeField`): its
     *  accessible name, the trigger's reading while unassigned, the
     *  ✕ that unassigns, and the tooltip naming the assignee (also
     *  the row avatar's). */
    assignee: string;
    assign: string;
    unassign: string;
    assignedTo: (who: string) => string;
    /** A list row's tooltip on the count of its notes' checklist. */
    checksDone: (done: number, total: number) => string;
    /** The task surface's attachments group (`spec/attachments.md`). */
    attachments: string;
    /** Accessible name of a file row's menu. */
    fileActions: (name: string) => string;
    fileDownload: string;
    fileDeleteTitle: string;
    fileDeleteConfirm: (name: string) => string;
    /** The Files page (`FilesView`, `FilePanel`): its column names and
     *  the labels of the selected file's details. */
    fileRename: string;
    fileColName: string;
    fileColItem: string;
    fileColWorkspace: string;
    fileColAdded: string;
    fileColSize: string;
    fileType: string;
    fileDimensions: string;
    fileDetails: string;
    /** The Files page's upload button, and its menu's entry for each
     *  workspace when several are open. */
    fileUpload: string;
    fileUploadTo: (workspace: string) => string;
    /** The same, for a workspace whose storage is full. */
    fileUploadToFull: (workspace: string) => string;
    /** The button's tooltip when there is one workspace and it is full. */
    storageFull: string;
    fileUploading: string;
    fileTooLarge: string;
    fileQuota: string;
    fileOffline: string;
    fileUnavailable: string;
    fileFailed: string;
    /** Alert when a move to another workspace stops because an
     *  attachment could not be copied there. */
    moveFilesFailed: (reason: string) => string;
    activity: string;
    activityCompleted: string;
    activityElapsed: string;
    /** Activity label for a cancelled item's closing stamp. */
    activityCancelled: string;
    /** The stamp of a binned item's move to the Bin. */
    activityBinned: string;
    duplicate: string;
    moveToBin: string;
    moveToList: string;
    /** Accessible name for the task dialog's lifecycle status badge —
     *  opens the workflow-state menu. */
    changeStatus: string;
    /** Row context-menu submenu that moves the target set to a workflow
     *  state (the menu twin of the task dialog's status badge). */
    status: string;
    /** Placeholder / accessible name for the filter box in the move-to-list
     *  picker's popover, naming the workspace whose lists it filters. */
    searchLists: (workspace: string) => string;
    /** Placeholder for the standalone move-to-list palette's filter box. */
    moveItem: string;
    moveItems: string;
    /** Empty state shown when the move-to-list filter excludes every list. */
    noMatchingLists: string;
    /** Tag marking the row for the list an item is already filed under, in
     *  the move-to-list picker. */
    currentList: string;
    /** Confirmation before a move between workspaces changes who can
     *  see the rows (`spec/sharing-plan.md` "Cross-doc move"). Title
     *  names the target workspace; the message is one or both of the
     *  sentences below. `members` is null while the count is unknown. */
    moveAcrossTitle: (target: string) => string;
    /** The target is shared: its members gain the rows. */
    moveAcrossExposes: (target: string, members: number | null, count: number) => string;
    /** A source is shared: its members lose the rows. */
    moveAcrossRemoves: (source: string, count: number) => string;
    /** List-menu checkbox toggling the per-row lifecycle
     *  state badge on the flat list view. */
    showState: string;
    /** Done view header filter (`DoneFilterMenu`): the trigger's name,
     *  its two submenus, the Lists submenu's text box and empty state,
     *  and the item dropping every check. */
    filter: string;
    filterWorkspaces: string;
    /** The Inbox filter's first check: every workspace, the default. */
    filterAllWorkspaces: string;
    filterLists: string;
    filterListsPlaceholder: string;
    filterNoLists: string;
    clearFilters: string;
    /** Done-view header button that puts the caret in the view's log row. */
    log: string;
    /** Title-field placeholder / indicator shown when the creation modal is
     *  logging an already-completed item. */
    logCompleted: string;
    /** Accessible name for the list-icon picker trigger in the header. */
    listIcon: string;
  };
  /** The list-icon picker (`IconPicker.tsx`). Icon names are English
   *  only, as titles over the grid. */
  listIcon: {
    /** Accessible name for the colour swatches. */
    color: string;
    /** The first swatch: no colour, the icon in the default ink. */
    plain: string;
    colors: {
      red: string;
      orange: string;
      yellow: string;
      green: string;
      blue: string;
      purple: string;
    };
  };
  board: {
    /** Header labels for the five fixed board lanes (spec/board.md),
     *  plus the Cancelled state label (not a lane: cancelled cards sit in
     *  the Done lane, but the status picker and badges still name it). */
    backlogLane: string;
    todoLane: string;
    inProgressLane: string;
    reviewLane: string;
    doneLane: string;
    cancelledLane: string;
    /** The one action in the menu under a lane's label. */
    hideColumn: string;
    /** The board header's button while lanes are hidden (its name;
     *  it shows an eye and the count); opens the hidden lanes' menu. */
    hiddenLanes: (count: number) => string;
    /** Name and tooltip of the header's display menu (list / board). */
    viewMode: string;
    /** That menu's two rows. */
    list: string;
    board: string;
    /** A row of the hidden-lanes menu: brings the lane back; `count` is
     *  the items in it. */
    unhideLane: (lane: string, count: number) => string;
    /** Last row of that menu, while more than one lane is hidden. */
    unhideAllLanes: string;
    /** List-menu action saving the current view as this list's default
     *  on every device (spec/board.md); disabled while it already is. */
    saveAsDefault: string;
    /** List-menu action dropping this device's display choices for the
     *  list, back to its saved default view. */
    restoreDefaults: string;
  };
  calendar: {
    /** The agenda's Overdue group: Open tasks whose date has passed. */
    overdue: string;
    /** Today's name: the agenda's day heading, the calendar's Today button. */
    today: string;
    /** Tomorrow's name on the agenda's day heading. */
    tomorrow: string;
    /** Accessible label for the calendar's previous-month button. */
    prevMonth: string;
    /** Accessible label for the calendar's next-month button. */
    nextMonth: string;
    /** Accessible label and tooltip of the mini calendar's button that
     *  folds it down to its header, and of the one that opens it out. */
    collapse: string;
    expand: string;
    /** Accessible description of a mini calendar day with an event on it. */
    hasEvent: string;
    /** Accessible name of the week grid's menu of how many days it
     *  shows. */
    daysShown: string;
    /** That menu's button and rows: a count of days ("7 days"). */
    days: (count: number) => string;
    /** Accessible label for the week grid's previous-week button. */
    prevWeek: string;
    /** Accessible label for the week grid's next-week button. */
    nextWeek: string;
    /** Accessible name of the week grid's all-day row heading, a button
     *  that expands and collapses the row (its text is `when.allDay`). */
    allDayEvents: string;
    /** Accessible name of an untitled task's checkbox on the week grid. */
    task: string;
    /** A day's count in the week grid's collapsed all-day row: "items",
     *  as the row holds day-only tasks beside all-day events. */
    eventCount: (count: number) => string;
  };
  when: {
    /** Section label / accessible name for the planned-date control. */
    label: string;
    /** Task-dialog date input placeholder when no planned date is set. */
    placeholder: string;
    /** Label of the task-dialog switch between an all-day and a timed `when`. */
    allDay: string;
    /** Badge + quick-action label for today's date. */
    today: string;
    /** Badge + quick-action label for tomorrow's date. */
    tomorrow: string;
    /** Quick action / context-menu action that removes the planned date. */
    remove: string;
    /** A date suggestion as it reads (`WhenSuggestion.tsx`); `label` is
     *  the resolved date, time included. */
    suggestion: (label: string) => string;
    /** Names of the two answers to a date suggestion (a tick and a ✕):
     *  take it as the date, or drop it. */
    suggestionYes: string;
    suggestionNo: string;
    /** Context-menu action that opens the item onto its date popover. */
    /** Label of the time field in the task surface's dates band. */
    time: string;
    /** ✕ beside the time field and the Remove row in its panel: blanks
     *  the time (back to all-day). */
    clearTime: string;
    /** Accessible name + placeholder of the time-zone field under the
     *  time row; blank, the time is floating. */
    zone: string;
    /** ✕ beside the zone field and the Remove row in its panel: the
     *  time is floating again. */
    clearZone: string;
    /** Accessible name + placeholder of the end-time field after the
     *  start time; typing an end stores a duration. */
    end: string;
    /** Accessible name of the end-date field under the end time: the day
     *  the span ends on, picked from a calendar. */
    endDate: string;
  };
  place: {
    /** Accessible name of the task-dialog place input. */
    label: string;
    /** The switch under a task's pinned place: alert near it. Names
     *  iOS, the only place the alert shows. */
    alert: string;
    /** Placeholder of the place input when no place is set. */
    placeholder: string;
    /** ✕ beside the input, and the Remove row under the results:
     *  removes the place. */
    remove: string;
    /** The blank run of the field beside the label link: starts an edit. */
    edit: string;
    /** Popover row offering the typed text as the label, as is. */
    asTyped: string;
    /** Popover note while a lookup runs. */
    searching: string;
    /** Popover note when a lookup found nothing. */
    noResults: string;
    /** Popover note when a lookup failed. */
    error: string;
    /** Title of the glyph on a result that is already on one of the
     *  user's items. */
    known: string;
    /** Link under the input to the place on the map. */
    openMap: string;
    /** Attribution line at the foot of the results popover. */
    credit: string;
  };
  /** The repeat menu under an event's switch (`RepeatField`). */
  repeat: {
    label: string;
    never: string;
    weekdays: string;
    /** The menu's last row, which opens the custom popover. */
    custom: string;
    /** Accessible name of that popover. */
    customLabel: string;
    /** "Every 2 weeks", the unit alone for one. */
    every: (unit: RepeatUnit, n: number) => string;
    /** `every` with the day it falls on, one of the next five. */
    join: (every: string, on: string) => string;
    /** `days` is a weekday's name, or a list of them. */
    onDays: (days: string) => string;
    /** `date` is the day of the month. */
    onDate: (date: number) => string;
    /** `date` is a day and month. */
    onYearDate: (date: string) => string;
    /** `nth` is 1 to 4, or -1 for the last. */
    onNth: (nth: number, weekday: string) => string;
    onNthOf: (nth: number, weekday: string, month: string) => string;
    until: (rule: string, day: string) => string;
    /** `n` occurrences in all. */
    count: (rule: string, n: number) => string;
    /** The popover: the word before the number, and the units after it. */
    everyLabel: string;
    unit: (unit: RepeatUnit, n: number) => string;
    unitLabel: string;
    daysLabel: string;
    dayLabel: string;
    endsLabel: string;
    noEnd: string;
    /** Before the end date's input, on the same line. */
    endsOn: string;
    /** Around the number of occurrences' input: "Ends after 10 times". */
    endsAfter: string;
    times: (n: number) => string;
    countLabel: string;
    done: string;
  };
  upcoming: {
    /** An empty day on the agenda, today included (unless "Hide empty days" is checked). */
    emptyDay: string;
    /** Accessible name of a day header's "+": `day` is its heading. */
    addOnDay: (day: string) => string;
    /** Week label at the end of the header of the day opening a week:
     *  `n` is its ISO week number. */
    week: (n: number) => string;
    /** Filter-menu option: leave out the days nothing is on. */
    hideEmptyDays: string;
    hidePastDays: string;
    /** Heading over the calendar's per-doc show / hide toggles. */
    /** Accessible name of the Event / Reminder menu under an item's date. */
    dateKind: string;
    /** Its two rows: the item happens on the date, or is to be done. */
    fixedEvent: string;
    reminder: string;
    /** The menu's hint while a multi-day span holds it on Event. */
    eventLockedHint: string;
    /** Leading the sub line of a timed row later today: how long until it starts,
     *  `span` already formatted ("2h 15m"). */
    startsIn: (span: string) => string;
    /** Sub-line label of a row of a multi-day span: which day of the
     *  span this is ("Day 2"). */
    spanDay: (day: number) => string;
    /** Time-lane label on the last day of a timed span: its end clock,
     *  `time` already formatted. Kept short: the lane is clock-time wide. */
    spanUntil: (time: string) => string;
  };
  sidePanel: {
    /** Accessible name of the desktop side panel. */
    title: string;
    /** All the panel shows while more than one row is selected (`n` ≥ 2). */
    selectedCount: (n: number) => string;
  };
  shortcuts: {
    title: string;
    newItem: string;
    openItem: string;
    toggleDone: string;
    toggleCancelled: string;
    toggleFocus: string;
    /** The bare `m` move-to-list palette. */
    moveToList: string;
    duplicate: string;
    copy: string;
    undo: string;
    redo: string;
    bin: string;
    switchList: string;
    switchLane: string;
    find: string;
    showShortcuts: string;
  };
  find: {
    placeholder: string;
    noMatches: string;
    /** Footer key hints. */
    hintSelect: string;
    hintOpen: string;
    hintMove: string;
    hintClose: string;
  };
  focus: {
    /** Add-to-focus context-menu action. */
    add: string;
    /** Remove-from-focus × affordance / context menu. */
    remove: string;
    /** Static Focus-membership badge shown on pinned list rows. */
    badge: string;
    /** Context-menu jump from the Focus lens to the item's home list. */
    showInList: (list: string) => string;
    /** Context-menu jump from a list / board to the item in the Focus lens. */
    showInFocus: string;
    /** Context-menu jump that opens a dated item over the calendar. */
    openInCalendar: string;
  };
  settings: {
    general: string;
    account: string;
    devices: string;
    /** Advanced section: one group per open workspace with its sync facts. */
    language: string;
    languageSpanish: string;
    languageEnglish: string;
    theme: string;
    auto: string;
    light: string;
    dark: string;
    /** Heading over the sidebar's switches in General. */
    sidebar: string;
    showListCounts: string;
    showMiniCalendar: string;
    showCalendar: string;
    showAssigned: string;
    showFiles: string;
    /** 12 / 24-hour clock preference; "Auto" reuses `auto`. */
    timeFormat: string;
    timeFormat12: string;
    timeFormat24: string;
    localOnlyAccount: string;
    loginToSeeDevices: string;
    email: string;
    /** The Account section's attachment storage row: its label and the
     *  pooled figures, already formatted as sizes. */
    storage: string;
    storageUsed: (used: string, limit: string) => string;
    thisDevice: string;
    lastSeen: string;
    deviceActions: string;
    renameDevice: string;
    revoke: string;
    revoking: string;
    revokeDeviceConfirm: (name: string) => string;
    failedToRenameDevice: string;
    failedToRevokeDevice: string;
    failedToLoadDevices: string;
    /** Account deletion (spec/auth.md §Account deletion): the row in
     *  the Account section and the confirmation that gates it on the
     *  typed email plus the password. */
    dangerZone: string;
    deleteAccount: string;
    deleteAccountHint: string;
    deleteAccountTitle: string;
    deleteAccountConfirm: string;
    deleteAccountExportHint: string;
    deleteAccountTypeEmail: (email: string) => string;
    deleteAccountPassword: string;
    deletingAccount: string;
    deleteAccountWrongPassword: string;
    deleteAccountFailed: string;
  };
  /** `SharingDialog` (members, invite links) and `InviteDialog` (the
   *  receiving end of a link); `spec/sharing-plan.md` §Invites. */
  sharing: {
    title: (name: string) => string;
    description: string;
    members: string;
    you: string;
    owner: string;
    inviteLink: string;
    linkHint: string;
    createLink: string;
    creating: string;
    copied: string;
    pendingLinks: string;
    createdAgo: (rel: string) => string;
    revoke: string;
    ownerOnly: string;
    loadFailed: string;
    createFailed: string;
    revokeFailed: string;
    memberMenu: string;
    removeMember: string;
    removeMemberTitle: string;
    removeMemberConfirm: (email: string) => string;
    removeMemberFailed: string;
    lastOwner: string;
    removedNotice: (name: string) => string;
    /** Avatar tooltip when the creator is no longer a member. */
    formerMember: string;
    inviteTitle: string;
    inviteFrom: (hint: string) => string;
    inviteSignIn: string;
    join: string;
    joining: string;
    signIn: string;
    notNow: string;
    inviteError: { invalid: string; gone: string; failed: string };
  };
  relative: {
    justNow: string;
    secondsAgo: (n: number) => string;
    minutesAgo: (n: number) => string;
    hoursAgo: (n: number) => string;
    yesterdayAt: (time: string) => string;
    daysAgo: (n: number) => string;
  };
};

const messagesByLanguage: Record<AppLanguage, Messages> = {
  es: {
    common: {
      loading: "Cargando…",
      add: "Añadir",
      close: "Cerrar",
      menu: "Menú",
      copy: "Copiar",
      paste: "Pegar",
      copyLink: "Copiar enlace",
      move: "Mover",
      delete: "Eliminar",
      restore: "Restaurar",
      cancel: "Cancelar",
      confirm: "Confirmar",
      open: "Abrir",
    },
    auth: {
      signIn: "Iniciar sesión",
      signUp: "Crear cuenta",
      email: "Correo",
      password: "Contraseña",
      derivingKeys: "Derivando claves…",
      signInOrUp: "Iniciar sesión o crear cuenta",
      changeEmail: "Cambiar",
      newAccountNote:
        "Aún no hay ninguna cuenta con este correo. Elige una contraseña para crearla.",
      serverMissingDeviceCredential: "el servidor no devolvió una credencial de dispositivo",
      resetPassword: "Restablecer contraseña",
      newPassword: "Nueva contraseña",
      recoveryCode: "Código de recuperación (12 palabras)",
      forgotPassword: "¿Olvidaste tu contraseña? Usa tu código de recuperación",
      backToSignIn: "Volver a iniciar sesión",
      recoveryCodeInvalid: "Eso no es un código de recuperación válido de 12 palabras",
      recoveryNotEnrolled: "Esta cuenta no tiene código de recuperación",
      signupRecoveryNote:
        "Recibirás un código de recuperación de 12 palabras. Es la única forma de volver a entrar si olvidas tu contraseña: Monoplan no puede restablecerla por ti.",
      recoveryTitle: "Tu código de recuperación",
      recoveryIntro:
        "Anota estas 12 palabras y guárdalas en un lugar seguro. Solo se muestran una vez y son la única forma de restablecer una contraseña olvidada.",
      recoverySaved: "He anotado estas 12 palabras",
      copied: "Copiado",
      continue: "Continuar",
      welcome:
        "Hola, te damos la bienvenida a Monoplan. Estás probando una versión alfa. Esto significa que puedes encontrarte con algunos errores, y todos los datos se borran una vez por semana.",
      continueWithoutAccount: "Continuar sin cuenta",
    },
    nav: {
      inbox: "Bandeja de entrada",
      customiseSidebar: "Personalizar barra lateral",
      focus: "Destacados",
      upcoming: "Próximos",
      calendar: "Calendario",
      assigned: "Asignadas",
      files: "Archivos",
      done: "Hecho",
      bin: "Papelera",
      archiveList: "Archivar",
      archived: "Archivada",
      unarchiveList: "Restaurar",
      archiveListTitle: (name) => `Archivar «${name}»`,
      archiveListKeepsOpen: (n) =>
        n === 1
          ? "Su elemento abierto se queda en la lista archivada."
          : `Sus ${n} elementos abiertos se quedan en la lista archivada.`,
      deleteList: "Eliminar",
      deleteListTitle: (name) => `Eliminar «${name}»`,
      deleteListConfirm: "Eliminar",
      deleteListToBin: "Sus elementos abiertos irán a la papelera.",
      deleteListShared: (ws) => `Todos en «${ws}» los verán.`,
      renameList: "Renombrar",
      expandList: "Mostrar listas anidadas",
      collapseList: "Ocultar listas anidadas",
      changeListIcon: "Cambiar icono",
      newList: "Nueva lista",
      createList: "Crear lista…",
      personal: "Personal",
      untitledDoc: "Espacio sin nombre",
      newDoc: "Nuevo espacio",
      newDocName: "Nombre del espacio",
      createDoc: "Crear",
      renameDoc: "Renombrar espacio",
      docMenu: "Menú del espacio",
      presenceGroup: "Quién está aquí",
      presenceHere: (email) => `${email} está aquí`,
      sharedWorkspace: (n) =>
        n === null
          ? "Espacio compartido"
          : `Espacio compartido · ${n} ${n === 1 ? "miembro" : "miembros"}`,
      deleteDoc: "Eliminar espacio",
      deleteDocConfirm: (name) =>
        `¿Eliminar «${name}»? Sus listas y elementos se eliminarán de todos los dispositivos y quienes lo compartan perderán el acceso. Esta acción no se puede deshacer.`,
      deleteDocTypeName: (name) => `Escribe «${name}» para confirmar.`,
      deleteDocFailed: "No se pudo eliminar el espacio",
      leaveDoc: "Salir del espacio",
      leaveDocConfirm: (name) =>
        `¿Salir de «${name}»? Se eliminará de tus dispositivos y perderás el acceso. Los demás miembros lo conservan; para volver necesitarás un nuevo enlace de invitación.`,
      leaveDocAction: "Salir",
      leaveDocFailed: "No se pudo salir del espacio",
      createDocFailed: "No se pudo crear el espacio",
      sharing: "Compartir…",
      connected: "Conectado",
      disconnected: "Desconectado",
      offline: "Sin conexión",
      synced: "Sincronizado",
      syncing: "Sincronizando",
      forked: "No se puede sincronizar",
      forkedNotice:
        "La copia del espacio en este dispositivo ya no puede sincronizarse. Expórtala o restablécela desde el servidor.",
      epochLabel: (n) => `epoch ${n}`,
      undo: "Deshacer",
      redo: "Rehacer",
      settings: "Ajustes",
      website: "Sitio web de Monoplan",
      privacy: "Política de privacidad",
      logOut: "Cerrar sesión",
      logOutTitle: "¿Cerrar sesión en Monoplan?",
      logOutConfirm:
        "Cerrar sesión elimina la copia local de tus datos en este dispositivo.",
      exportJson: "Exportar JSON",
      exportFailed: "No se pudo exportar",
      importJson: "Importar JSON",
      importSucceeded: (items, lists, existing) =>
        `Importado: ${items} elemento${items === 1 ? "" : "s"}, ${lists} lista${lists === 1 ? "" : "s"}` +
        (existing > 0 ? `; ${existing} ya existía${existing === 1 ? "" : "n"}` : ""),
      importFailed: "No se pudo importar el archivo",
    },
    workspace: {
      emptyBin: "Vaciar papelera",
      emptyBinTitle: "Vaciar papelera",
      emptyBinConfirm: "¿Seguro que quieres borrar permanentemente los elementos de la papelera?",
      newItemPlaceholder: "Añadir un elemento…",
      untitled: "Sin título",
      emptyState: "Nada aquí.",
      notes: "Notas",
      notesFormatting: "Formato",
      notesBold: "Negrita",
      notesItalic: "Cursiva",
      notesStrike: "Tachado",
      notesHighlight: "Resaltado",
      notesCode: "Código",
      notesLink: "Enlace",
      notesLinkPlaceholder: "Pega o escribe un enlace",
      notesHeading1: "Título 1",
      notesHeading2: "Título 2",
      notesHeading3: "Título 3",
      notesBulleted: "Lista con viñetas",
      notesNumbered: "Lista numerada",
      notesChecklist: "Lista de tareas",
      notesFile: "Archivo",
      binnedStatus: "Eliminado",
      markDone: "Marcar como hecho",
      markNotDone: "Marcar como no hecho",
      markCancelled: "Cancelar",
      reopen: "Reabrir",
      activityCreated: "Creado",
      activityCreatedBy: "Creado por",
      assignee: "Responsable",
      assign: "Asignar",
      unassign: "Quitar responsable",
      assignedTo: (who) => `Asignado a ${who}`,
      checksDone: (done, total) => `${done} de ${total} hechas`,
      attachments: "Archivos adjuntos",
      fileActions: (name) => `Acciones de ${name}`,
      fileDownload: "Descargar",
      fileDeleteTitle: "Eliminar archivo",
      fileDeleteConfirm: (name) =>
        `¿Seguro que quieres eliminar ${name} permanentemente? No se puede deshacer.`,
      fileRename: "Renombrar",
      fileColName: "Nombre",
      fileColItem: "Elemento",
      fileColWorkspace: "Espacio",
      fileColAdded: "Añadido",
      fileColSize: "Tamaño",
      fileType: "Tipo",
      fileDimensions: "Dimensiones",
      fileDetails: "Detalles del archivo",
      fileUpload: "Subir archivos",
      fileUploadTo: (workspace) => `Subir a ${workspace}`,
      fileUploadToFull: (workspace) => `Subir a ${workspace} (almacenamiento lleno)`,
      storageFull: "Almacenamiento lleno",
      fileUploading: "Subiendo…",
      fileTooLarge: "Supera los 25 MB",
      fileQuota: "No queda almacenamiento suficiente",
      fileOffline: "Sin conexión",
      fileUnavailable: "Ya no está disponible",
      fileFailed: "No se pudo completar",
      moveFilesFailed: (reason) =>
        `No se movió nada: no se pudieron copiar los archivos adjuntos (${reason}).`,
      activity: "Actividad",
      activityCompleted: "Completado",
      activityElapsed: "Transcurrido",
      activityCancelled: "Cancelado",
      activityBinned: "Eliminado",
      duplicate: "Duplicar",
      moveToBin: "Mover a la papelera",
      moveToList: "Mover a la lista",
      changeStatus: "Cambiar estado",
      status: "Estado",
      searchLists: (workspace) =>
        workspace ? `Buscar listas en ${workspace}` : "Buscar listas",
      moveItem: "Mover elemento",
      moveItems: "Mover elementos",
      noMatchingLists: "No hay listas coincidentes",
      currentList: "Actual",
      moveAcrossTitle: (target) => `¿Mover a ${target}?`,
      moveAcrossExposes: (target, n, count) =>
        `${count > 1 ? `Estos ${count} elementos serán visibles` : "Este elemento será visible"} para ${
          n === null ? "todas las personas" : `los ${n} miembros`
        } de ${target}.`,
      moveAcrossRemoves: (source, count) =>
        `${count > 1 ? "Se quitarán" : "Se quitará"} de ${source} para todos sus miembros.`,
      showState: "Mostrar estado",
      filter: "Filtrar",
      filterWorkspaces: "Espacios",
      filterAllWorkspaces: "Todos los espacios",
      filterLists: "Listas",
      filterListsPlaceholder: "Filtrar listas",
      filterNoLists: "Sin listas",
      clearFilters: "Quitar filtros",
      log: "Registrar",
      logCompleted: "Registrar elemento completado",
      listIcon: "Icono de la lista",
    },
    listIcon: {
      color: "Color",
      plain: "Sin color",
      colors: {
        red: "Rojo",
        orange: "Naranja",
        yellow: "Amarillo",
        green: "Verde",
        blue: "Azul",
        purple: "Morado",
      },
    },
    board: {
      backlogLane: "Pendiente",
      todoLane: "Preparado",
      inProgressLane: "En curso",
      reviewLane: "Revisión",
      doneLane: "Hecho",
      cancelledLane: "Cancelado",
      hideColumn: "Ocultar",
      hiddenLanes: (count) => (count === 1 ? "1 oculta" : `${count} ocultas`),
      viewMode: "Vista",
      list: "Lista",
      board: "Tablero",
      unhideLane: (lane, count) => `Mostrar ${lane} (${count})`,
      unhideAllLanes: "Mostrar todas",
      saveAsDefault: "Guardar vista como predeterminada",
      restoreDefaults: "Restaurar vista predeterminada",
    },
    calendar: {
      overdue: "Vencido",
      today: "Hoy",
      tomorrow: "Mañana",
      prevMonth: "Mes anterior",
      nextMonth: "Mes siguiente",
      collapse: "Contraer",
      expand: "Expandir",
      hasEvent: "Tiene eventos",
      daysShown: "Días visibles",
      days: (count) => `${count} días`,
      prevWeek: "Semana anterior",
      nextWeek: "Semana siguiente",
      allDayEvents: "Elementos de todo el día",
      task: "Tarea",
      eventCount: (count) => `${count} ${count === 1 ? "elemento" : "elementos"}`,
    },
    when: {
      label: "Fecha",
      placeholder: "Fecha",
      allDay: "Todo el día",
      today: "Hoy",
      tomorrow: "Mañana",
      remove: "Quitar fecha",
      suggestion: (label) => `Sugerida: ${label}`,
      suggestionYes: "Usar la fecha sugerida",
      suggestionNo: "Descartar la sugerencia",
      time: "Hora",
      clearTime: "Quitar hora",
      zone: "Zona horaria",
      clearZone: "Quitar zona horaria",
      end: "Fin",
      endDate: "Fecha de fin",
    },
    place: {
      label: "Lugar",
      alert: "Avisar al estar cerca (iOS)",
      placeholder: "Ubicación",
      remove: "Quitar lugar",
      edit: "Editar lugar",
      asTyped: "Tal como está escrito",
      searching: "Buscando…",
      noResults: "Sin resultados",
      error: "No se pudo buscar",
      known: "Usado antes",
      openMap: "Abrir mapa",
      credit: "© Colaboradores de OpenStreetMap",
    },
    repeat: {
      label: "Repetir",
      never: "No se repite",
      weekdays: "Cada día laborable",
      custom: "Personalizar…",
      customLabel: "Repetición personalizada",
      every: (unit, n) => `Cada ${n === 1 ? "" : `${n} `}${unitEs(unit, n)}`,
      join: (every, on) => `${every}, ${on}`,
      onDays: (days) => `el ${days}`,
      onDate: (date) => `el día ${date}`,
      onYearDate: (date) => `el ${date}`,
      onNth: (nth, weekday) => `el ${NTH_ES[nth]} ${weekday}`,
      onNthOf: (nth, weekday, month) => `el ${NTH_ES[nth]} ${weekday} de ${month}`,
      until: (rule, day) => `${rule}, hasta el ${day}`,
      count: (rule, n) => `${rule}, ${n} ${n === 1 ? "vez" : "veces"} en total`,
      everyLabel: "Cada",
      unit: unitEs,
      unitLabel: "Unidad",
      daysLabel: "Días de la semana",
      dayLabel: "Día del mes",
      endsLabel: "Fin",
      noEnd: "Continúa indefinidamente",
      endsOn: "Termina el",
      endsAfter: "Termina tras",
      times: (n) => (n === 1 ? "vez" : "veces"),
      countLabel: "Número de veces",
      done: "Listo",
    },
    upcoming: {
      emptyDay: "Nada programado",
      addOnDay: (day) => `Añadir elemento: ${day}`,
      week: (n) => `Semana ${n}`,
      hideEmptyDays: "Ocultar días vacíos",
      hidePastDays: "Ocultar días pasados",
      dateKind: "Tipo de fecha",
      fixedEvent: "Evento",
      reminder: "Recordatorio",
      eventLockedHint: "Lo que dura más de un día siempre es un evento",
      startsIn: (span) => `en ${span}`,
      spanDay: (day) => `Día ${day}`,
      spanUntil: (time) => `hasta ${time}`,
    },
    sidePanel: {
      title: "Barra de contexto",
      selectedCount: (n) => `${n} elementos seleccionados`,
    },
    shortcuts: {
      title: "Atajos de teclado",
      newItem: "Nuevo elemento",
      openItem: "Abrir elemento",
      toggleDone: "Marcar como hecho",
      toggleCancelled: "Cancelar / reabrir",
      toggleFocus: "Destacar o quitar de Destacados",
      moveToList: "Mover a la lista",
      duplicate: "Duplicar",
      copy: "Copiar",
      undo: "Deshacer",
      redo: "Rehacer",
      bin: "Mover a la papelera",
      switchList: "Cambiar de vista",
      switchLane: "Cambiar de carril / día",
      find: "Buscar",
      showShortcuts: "Mostrar atajos",
    },
    find: {
      placeholder: "Buscar",
      noMatches: "Sin resultados",
      hintSelect: "Navegar",
      hintOpen: "Abrir",
      hintMove: "Mover",
      hintClose: "Cerrar",
    },
    focus: {
      add: "Destacar",
      remove: "Quitar de Destacados",
      badge: "Destacado",
      showInList: (list: string) => `Ver en ${list}`,
      showInFocus: "Ver en Destacados",
      openInCalendar: "Abrir en el calendario",
    },
    settings: {
      general: "General",
      account: "Cuenta",
      devices: "Dispositivos",
      language: "Idioma",
      languageSpanish: "Español",
      languageEnglish: "English",
      theme: "Tema",
      auto: "Auto",
      light: "Claro",
      dark: "Oscuro",
      sidebar: "Barra lateral",
      showListCounts: "Contadores de listas",
      showMiniCalendar: "Minicalendario",
      showCalendar: "Calendario",
      showAssigned: "Asignadas",
      showFiles: "Archivos",
      timeFormat: "Formato de hora",
      timeFormat12: "12 h",
      timeFormat24: "24 h",
      localOnlyAccount:
        "Estás usando una cuenta solo local. Usa Iniciar sesión o Crear cuenta desde el menú de la cuenta para hacer copia de seguridad de tus datos y sincronizar entre dispositivos.",
      loginToSeeDevices: "Inicia sesión para ver los dispositivos vinculados a tu cuenta.",
      email: "Correo",
      storage: "Almacenamiento",
      storageUsed: (used, limit) => `${used} de ${limit} usados`,
      thisDevice: "Este dispositivo",
      lastSeen: "Última vez visto",
      deviceActions: "Acciones del dispositivo",
      renameDevice: "Renombrar",
      revoke: "Revocar",
      revoking: "Revocando…",
      revokeDeviceConfirm: (name) =>
        `¿Revocar «${name}»? Tendrá que volver a iniciar sesión para sincronizar.`,
      failedToRenameDevice: "No se pudo renombrar el dispositivo",
      failedToRevokeDevice: "No se pudo revocar el dispositivo",
      failedToLoadDevices: "No se pudieron cargar los dispositivos",
      dangerZone: "Zona de peligro",
      deleteAccount: "Eliminar cuenta",
      deleteAccountHint: "Borra la cuenta y todos sus datos del servidor.",
      deleteAccountTitle: "¿Eliminar tu cuenta?",
      deleteAccountConfirm:
        "Tu espacio Personal y todos los espacios que te pertenecen se borran del servidor para todo el mundo, incluidas las personas con quienes los compartes. Sales de los espacios compartidos contigo. Se cierra la sesión en todos tus dispositivos y la copia local de este navegador se elimina. No se puede deshacer.",
      deleteAccountExportHint:
        "Para conservar una copia, exporta cada espacio antes de continuar:",
      deleteAccountTypeEmail: (email) => `Escribe ${email} para confirmar.`,
      deleteAccountPassword: "Contraseña",
      deletingAccount: "Eliminando…",
      deleteAccountWrongPassword: "Contraseña incorrecta. No se ha eliminado nada.",
      deleteAccountFailed: "No se pudo eliminar la cuenta. No se ha eliminado nada.",
    },
    sharing: {
      title: (name) => `Compartir «${name}»`,
      description:
        "Quien se une ve todo este espacio, incluido su historial.",
      members: "Miembros",
      you: "Tú",
      owner: "Propietario",
      inviteLink: "Enlace de invitación",
      linkHint: "De un solo uso y caduca en 7 días.",
      createLink: "Crear enlace de invitación",
      creating: "Creando…",
      copied: "Copiado",
      pendingLinks: "Enlaces sin usar",
      createdAgo: (rel) => `Creado ${rel}`,
      revoke: "Revocar",
      ownerOnly: "Solo el propietario del espacio puede invitar.",
      loadFailed: "No se pudieron cargar los detalles",
      createFailed: "No se pudo crear el enlace",
      revokeFailed: "No se pudo revocar el enlace",
      memberMenu: "Opciones del miembro",
      removeMember: "Quitar usuario",
      removeMemberTitle: "¿Quitar usuario?",
      removeMemberConfirm: (email) =>
        `${email} dejará de recibir cambios de este espacio. Lo que ya haya sincronizado sigue en sus dispositivos.`,
      removeMemberFailed: "No se pudo quitar al usuario",
      lastOwner: "El espacio necesita al menos un propietario.",
      removedNotice: (name) => `Te han quitado del espacio «${name}». Se ha eliminado de este dispositivo.`,
      formerMember: "Un antiguo miembro",
      inviteTitle: "Te han invitado",
      inviteFrom: (hint) => `${hint} te invita a un espacio compartido.`,
      inviteSignIn: "Inicia sesión o crea una cuenta para unirte.",
      join: "Unirme",
      joining: "Uniéndote…",
      signIn: "Iniciar sesión",
      notNow: "Ahora no",
      inviteError: {
        invalid: "Este enlace de invitación no es válido.",
        gone: "Este enlace de invitación ha caducado o ya se ha usado.",
        failed: "No se pudo unir al espacio.",
      },
    },
    relative: {
      justNow: "ahora mismo",
      secondsAgo: (n) => `hace ${n} s`,
      minutesAgo: (n) => `hace ${n} min`,
      hoursAgo: (n) => `hace ${n} h`,
      yesterdayAt: (time) => `Ayer ${time}`,
      daysAgo: (n) => `hace ${n} día${n === 1 ? "" : "s"}`,
    },
  },
  en: {
    common: {
      loading: "Loading…",
      add: "Add",
      close: "Close",
      menu: "Menu",
      copy: "Copy",
      paste: "Paste",
      copyLink: "Copy link",
      move: "Move",
      delete: "Delete",
      restore: "Restore",
      cancel: "Cancel",
      confirm: "Confirm",
      open: "Open",
    },
    auth: {
      signIn: "Sign in",
      signUp: "Create account",
      email: "Email",
      password: "Password",
      derivingKeys: "Deriving keys…",
      signInOrUp: "Sign in or create account",
      changeEmail: "Change",
      newAccountNote: "No account uses this email yet. Choose a password to create one.",
      serverMissingDeviceCredential: "server did not return a device credential",
      resetPassword: "Reset password",
      newPassword: "New password",
      recoveryCode: "Recovery code (12 words)",
      forgotPassword: "Forgot your password? Use your recovery code",
      backToSignIn: "Back to sign in",
      recoveryCodeInvalid: "That is not a valid 12-word recovery code",
      recoveryNotEnrolled: "This account has no recovery code",
      signupRecoveryNote:
        "You will get a 12-word recovery code. It is the only way back in if you forget your password: Monoplan cannot reset it for you.",
      recoveryTitle: "Your recovery code",
      recoveryIntro:
        "Write these 12 words down and keep them somewhere safe. They are shown only once and are the only way to reset a forgotten password.",
      recoverySaved: "I have written down these 12 words",
      copied: "Copied",
      continue: "Continue",
      welcome:
        "Hi, welcome to Monoplan. You're trying an alpha build. This means you might run into some bugs, and all data is deleted once a week.",
      continueWithoutAccount: "Continue without an account",
    },
    nav: {
      inbox: "Inbox",
      customiseSidebar: "Customise sidebar",
      focus: "Starred",
      upcoming: "Upcoming",
      calendar: "Calendar",
      assigned: "Assigned",
      files: "Files",
      done: "Done",
      bin: "Bin",
      archiveList: "Archive",
      archived: "Archived",
      unarchiveList: "Unarchive",
      archiveListTitle: (name) => `Archive “${name}”`,
      archiveListKeepsOpen: (n) =>
        n === 1
          ? "Its open item stays in the archived list."
          : `Its ${n} open items stay in the archived list.`,
      deleteList: "Delete",
      deleteListTitle: (name) => `Delete “${name}”`,
      deleteListConfirm: "Delete",
      deleteListToBin: "Its open items go to the Bin.",
      deleteListShared: (ws) => `Everyone in “${ws}” will see them.`,
      renameList: "Rename",
      expandList: "Show nested lists",
      collapseList: "Hide nested lists",
      changeListIcon: "Change icon",
      newList: "New list",
      createList: "Create list…",
      personal: "Personal",
      untitledDoc: "Untitled workspace",
      newDoc: "New workspace",
      newDocName: "Workspace name",
      createDoc: "Create",
      renameDoc: "Rename workspace",
      docMenu: "Workspace menu",
      presenceGroup: "Who's here",
      presenceHere: (email) => `${email} is here`,
      sharedWorkspace: (n) =>
        n === null ? "Shared workspace" : `Shared workspace · ${n} ${n === 1 ? "member" : "members"}`,
      deleteDoc: "Delete workspace",
      deleteDocConfirm: (name) =>
        `Delete “${name}”? Its lists and items are removed from every device, and anyone it is shared with loses access. This cannot be undone.`,
      deleteDocTypeName: (name) => `Type “${name}” to confirm.`,
      deleteDocFailed: "Could not delete workspace",
      leaveDoc: "Leave workspace",
      leaveDocConfirm: (name) =>
        `Leave “${name}”? It is removed from your devices and you lose access. The other members keep it; you will need a new invite link to rejoin.`,
      leaveDocAction: "Leave",
      leaveDocFailed: "Could not leave workspace",
      createDocFailed: "Could not create workspace",
      sharing: "Sharing…",
      connected: "Connected",
      disconnected: "Disconnected",
      offline: "Offline",
      synced: "Synced",
      syncing: "Syncing",
      forked: "Can't sync",
      forkedNotice:
        "This device's copy of the workspace can no longer sync. Export it, or reset it from the server.",
      epochLabel: (n) => `epoch ${n}`,
      undo: "Undo",
      redo: "Redo",
      settings: "Settings",
      website: "Monoplan website",
      privacy: "Privacy policy",
      logOut: "Sign out",
      logOutTitle: "Sign out of Monoplan?",
      logOutConfirm:
        "Signing out removes this device's local copy of your data.",
      exportJson: "Export JSON",
      exportFailed: "Could not export",
      importJson: "Import JSON",
      importSucceeded: (items, lists, existing) =>
        `Imported ${items} item${items === 1 ? "" : "s"}, ${lists} list${lists === 1 ? "" : "s"}` +
        (existing > 0 ? `; ${existing} already present, skipped` : ""),
      importFailed: "Could not import file",
    },
    workspace: {
      emptyBin: "Empty",
      emptyBinTitle: "Empty bin",
      emptyBinConfirm: "Are you sure you want to permanently erase items in the bin?",
      newItemPlaceholder: "Add an item…",
      untitled: "Untitled",
      emptyState: "Nothing here.",
      notes: "Notes",
      notesFormatting: "Formatting",
      notesBold: "Bold",
      notesItalic: "Italic",
      notesStrike: "Strikethrough",
      notesHighlight: "Highlight",
      notesCode: "Code",
      notesLink: "Link",
      notesLinkPlaceholder: "Paste or type a link",
      notesHeading1: "Heading 1",
      notesHeading2: "Heading 2",
      notesHeading3: "Heading 3",
      notesBulleted: "Bulleted list",
      notesNumbered: "Numbered list",
      notesChecklist: "Checklist",
      notesFile: "File",
      binnedStatus: "Binned",
      markDone: "Mark as done",
      markNotDone: "Mark as not done",
      markCancelled: "Cancel",
      reopen: "Reopen",
      activityCreated: "Created",
      activityCreatedBy: "Created by",
      assignee: "Assignee",
      assign: "Assign",
      unassign: "Unassign",
      assignedTo: (who) => `Assigned to ${who}`,
      checksDone: (done, total) => `${done} of ${total} done`,
      attachments: "Attachments",
      fileActions: (name) => `Actions for ${name}`,
      fileDownload: "Download",
      fileDeleteTitle: "Delete file",
      fileDeleteConfirm: (name) =>
        `Are you sure you want to permanently delete ${name}? This cannot be undone.`,
      fileRename: "Rename",
      fileColName: "Name",
      fileColItem: "Item",
      fileColWorkspace: "Workspace",
      fileColAdded: "Added",
      fileColSize: "Size",
      fileType: "Type",
      fileDimensions: "Dimensions",
      fileDetails: "File details",
      fileUpload: "Upload files",
      fileUploadTo: (workspace) => `Upload to ${workspace}`,
      fileUploadToFull: (workspace) => `Upload to ${workspace} (storage full)`,
      storageFull: "Storage is full",
      fileUploading: "Uploading…",
      fileTooLarge: "Over 25 MB",
      fileQuota: "Not enough storage left",
      fileOffline: "Offline",
      fileUnavailable: "No longer available",
      fileFailed: "Couldn't complete",
      moveFilesFailed: (reason) =>
        `Nothing was moved: the attachments couldn't be copied (${reason}).`,
      activity: "Activity",
      activityCompleted: "Completed",
      activityElapsed: "Elapsed",
      activityCancelled: "Cancelled",
      activityBinned: "Binned",
      duplicate: "Duplicate",
      moveToBin: "Move to bin",
      moveToList: "Move to list",
      changeStatus: "Change status",
      status: "Status",
      searchLists: (workspace) =>
        workspace ? `Search lists in ${workspace}` : "Search lists",
      moveItem: "Move item",
      moveItems: "Move items",
      noMatchingLists: "No matching lists",
      currentList: "Current",
      moveAcrossTitle: (target) => `Move to ${target}?`,
      moveAcrossExposes: (target, n, count) =>
        `${count > 1 ? `These ${count} items` : "This item"} will be visible to ${
          n === null ? "everyone in" : `all ${n} members of`
        } ${target}.`,
      moveAcrossRemoves: (source, count) =>
        `${count > 1 ? "They" : "It"} will be removed from ${source} for everyone there.`,
      showState: "Show state",
      filter: "Filter",
      filterWorkspaces: "Workspaces",
      filterAllWorkspaces: "All workspaces",
      filterLists: "Lists",
      filterListsPlaceholder: "Filter lists",
      filterNoLists: "No lists",
      clearFilters: "Clear filters",
      log: "Log",
      logCompleted: "Log completed item",
      listIcon: "List icon",
    },
    listIcon: {
      color: "Colour",
      plain: "No colour",
      colors: {
        red: "Red",
        orange: "Orange",
        yellow: "Yellow",
        green: "Green",
        blue: "Blue",
        purple: "Purple",
      },
    },
    board: {
      backlogLane: "Backlog",
      todoLane: "Ready",
      inProgressLane: "In progress",
      reviewLane: "Review",
      doneLane: "Done",
      cancelledLane: "Cancelled",
      hideColumn: "Hide",
      hiddenLanes: (count) => `${count} hidden`,
      viewMode: "Display",
      list: "List",
      board: "Board",
      unhideLane: (lane, count) => `Unhide ${lane} (${count})`,
      unhideAllLanes: "Unhide all",
      saveAsDefault: "Save view as default",
      restoreDefaults: "Restore view defaults",
    },
    calendar: {
      overdue: "Overdue",
      today: "Today",
      tomorrow: "Tomorrow",
      prevMonth: "Previous month",
      nextMonth: "Next month",
      collapse: "Collapse",
      expand: "Expand",
      hasEvent: "Has events",
      daysShown: "Days shown",
      days: (count) => `${count} days`,
      prevWeek: "Previous week",
      nextWeek: "Next week",
      allDayEvents: "All day items",
      task: "Task",
      eventCount: (count) => `${count} ${count === 1 ? "item" : "items"}`,
    },
    when: {
      label: "Date",
      placeholder: "Date",
      allDay: "All day",
      today: "Today",
      tomorrow: "Tomorrow",
      remove: "Remove date",
      suggestion: (label) => `Suggested: ${label}`,
      suggestionYes: "Use suggested date",
      suggestionNo: "Dismiss suggestion",
      time: "Time",
      clearTime: "Remove time",
      zone: "Time zone",
      clearZone: "Remove time zone",
      end: "End",
      endDate: "End date",
    },
    place: {
      label: "Place",
      alert: "Notify when nearby (iOS)",
      placeholder: "Location",
      remove: "Remove place",
      edit: "Edit place",
      asTyped: "As typed",
      searching: "Searching…",
      noResults: "No results",
      error: "Lookup failed",
      known: "Used before",
      openMap: "Open map",
      credit: "© OpenStreetMap contributors",
    },
    repeat: {
      label: "Repeat",
      never: "Does not repeat",
      weekdays: "Every weekday",
      custom: "Custom…",
      customLabel: "Custom repeat",
      every: (unit, n) => `Every ${n === 1 ? "" : `${n} `}${unitEn(unit, n)}`,
      join: (every, on) => `${every} ${on}`,
      onDays: (days) => `on ${days}`,
      onDate: (date) => `on the ${ordinal(date)}`,
      onYearDate: (date) => `on ${date}`,
      onNth: (nth, weekday) => `on the ${NTH_EN[nth]} ${weekday}`,
      onNthOf: (nth, weekday, month) => `on the ${NTH_EN[nth]} ${weekday} of ${month}`,
      until: (rule, day) => `${rule}, until ${day}`,
      count: (rule, n) => `${rule}, ${n} ${n === 1 ? "time" : "times"} in total`,
      everyLabel: "Every",
      unit: unitEn,
      unitLabel: "Unit",
      daysLabel: "Days of the week",
      dayLabel: "Day of the month",
      endsLabel: "Ends",
      noEnd: "Continues indefinitely",
      endsOn: "Ends on",
      endsAfter: "Ends after",
      times: (n) => (n === 1 ? "time" : "times"),
      countLabel: "Number of times",
      done: "Done",
    },
    upcoming: {
      emptyDay: "Nothing scheduled",
      addOnDay: (day) => `Add item on ${day}`,
      week: (n) => `Week ${n}`,
      hideEmptyDays: "Hide empty days",
      hidePastDays: "Hide past days",
      dateKind: "Date type",
      fixedEvent: "Event",
      reminder: "Reminder",
      eventLockedHint: "Anything longer than a day is always an event",
      startsIn: (span) => `in ${span}`,
      spanDay: (day) => `Day ${day}`,
      spanUntil: (time) => `until ${time}`,
    },
    sidePanel: {
      title: "Context sidebar",
      selectedCount: (n) => `${n} items selected`,
    },
    shortcuts: {
      title: "Keyboard shortcuts",
      newItem: "New item",
      openItem: "Open item",
      toggleDone: "Toggle done",
      toggleCancelled: "Cancel / reopen",
      toggleFocus: "Toggle star",
      moveToList: "Move to list",
      duplicate: "Duplicate",
      copy: "Copy",
      undo: "Undo",
      redo: "Redo",
      bin: "Move to bin",
      switchList: "Switch view",
      switchLane: "Switch lane / day",
      find: "Find",
      showShortcuts: "Show shortcuts",
    },
    find: {
      placeholder: "Find",
      noMatches: "No matches",
      hintSelect: "Navigate",
      hintOpen: "Open",
      hintMove: "Move",
      hintClose: "Close",
    },
    focus: {
      add: "Star",
      remove: "Unstar",
      badge: "Starred",
      showInList: (list: string) => `Show in ${list}`,
      showInFocus: "Show in Starred",
      openInCalendar: "Open in calendar",
    },
    settings: {
      general: "General",
      account: "Account",
      devices: "Devices",
      language: "Language",
      languageSpanish: "Español",
      languageEnglish: "English",
      theme: "Theme",
      auto: "Auto",
      light: "Light",
      dark: "Dark",
      sidebar: "Sidebar",
      showListCounts: "List counts",
      showMiniCalendar: "Mini calendar",
      showCalendar: "Calendar",
      showAssigned: "Assigned",
      showFiles: "Files",
      timeFormat: "Time format",
      timeFormat12: "12h",
      timeFormat24: "24h",
      localOnlyAccount:
        "You're using a local-only account. Use Sign in or Sign up from the account menu to back up your data and sync across devices.",
      loginToSeeDevices: "Log in to see devices linked to your account.",
      email: "Email",
      storage: "Storage",
      storageUsed: (used, limit) => `${used} of ${limit} used`,
      thisDevice: "This device",
      lastSeen: "Last seen",
      deviceActions: "Device actions",
      renameDevice: "Rename",
      revoke: "Revoke",
      revoking: "Revoking…",
      revokeDeviceConfirm: (name) =>
        `Revoke “${name}”? It will need to sign in again to sync.`,
      failedToRenameDevice: "Failed to rename device",
      failedToRevokeDevice: "Failed to revoke device",
      failedToLoadDevices: "Failed to load devices",
      dangerZone: "Danger zone",
      deleteAccount: "Delete account",
      deleteAccountHint: "Erase the account and all of its data from the server.",
      deleteAccountTitle: "Delete your account?",
      deleteAccountConfirm:
        "Your Personal workspace and every workspace you own are erased from the server for everyone, including anyone you share them with. You leave the workspaces shared with you. All your devices are signed out and the local copy in this browser is removed. This cannot be undone.",
      deleteAccountExportHint:
        "To keep a copy, export each workspace before you continue:",
      deleteAccountTypeEmail: (email) => `Type ${email} to confirm.`,
      deleteAccountPassword: "Password",
      deletingAccount: "Deleting…",
      deleteAccountWrongPassword: "Wrong password. Nothing was deleted.",
      deleteAccountFailed: "Could not delete the account. Nothing was deleted.",
    },
    sharing: {
      title: (name) => `Share “${name}”`,
      description:
        "Anyone who joins can read everything in this workspace, including its history.",
      members: "Members",
      you: "You",
      owner: "Owner",
      inviteLink: "Invite link",
      linkHint: "Single use, expires in 7 days.",
      createLink: "Create invite link",
      creating: "Creating…",
      copied: "Copied",
      pendingLinks: "Unused links",
      createdAgo: (rel) => `Created ${rel}`,
      revoke: "Revoke",
      ownerOnly: "Only the workspace owner can invite people.",
      loadFailed: "Could not load sharing details",
      createFailed: "Could not create the link",
      revokeFailed: "Could not revoke the link",
      memberMenu: "Member options",
      removeMember: "Remove user",
      removeMemberTitle: "Remove user?",
      removeMemberConfirm: (email) =>
        `${email} will stop receiving changes to this workspace. Anything they already synced stays on their devices.`,
      removeMemberFailed: "Could not remove the user",
      lastOwner: "A workspace needs at least one owner.",
      removedNotice: (name) => `You were removed from “${name}”. It has been removed from this device.`,
      formerMember: "A former member",
      inviteTitle: "You're invited",
      inviteFrom: (hint) => `${hint} has invited you to a shared workspace.`,
      inviteSignIn: "Sign in or create an account to join.",
      join: "Join",
      joining: "Joining…",
      signIn: "Sign in",
      notNow: "Not now",
      inviteError: {
        invalid: "This invite link isn't valid.",
        gone: "This invite link has expired or was already used.",
        failed: "Could not join the workspace.",
      },
    },
    relative: {
      justNow: "just now",
      secondsAgo: (n) => `${n}s ago`,
      minutesAgo: (n) => `${n}m ago`,
      hoursAgo: (n) => `${n}h ago`,
      yesterdayAt: (time) => `Yesterday ${time}`,
      daysAgo: (n) => `${n} day${n === 1 ? "" : "s"} ago`,
    },
  },
};

type AppI18nContextValue = {
  language: Accessor<AppLanguage>;
  setLanguage: (language: AppLanguage) => void;
  localeCode: Accessor<string>;
  messages: Accessor<Messages>;
};

const AppI18nContext = createContext<AppI18nContextValue>();

export function AppI18nProvider(props: { children: JSX.Element }) {
  const [language, setLanguageSignal] = createSignal<AppLanguage>(readLanguage());
  const localeCode = createMemo(() => localeFor(language()));
  const messages = createMemo(() => messagesByLanguage[language()]);

  const setLanguage = (language: AppLanguage) => {
    setLanguageSignal(language);
    writeLanguage(language);
  };

  return (
    <AppI18nContext
      value={{
        language,
        setLanguage,
        localeCode,
        messages,
      }}
    >
      <KobalteI18nProvider locale={localeCode()}>
        {props.children}
      </KobalteI18nProvider>
    </AppI18nContext>
  );
}

export function useAppI18n(): {
  m: Accessor<Messages>;
  language: Accessor<AppLanguage>;
  setLanguage: (language: AppLanguage) => void;
  locale: Accessor<string>;
  direction: Accessor<"ltr" | "rtl">;
} {
  // Throws ContextNotFoundError outside an AppI18nProvider.
  const ctx = useContext(AppI18nContext);
  const { locale, direction } = useLocale();
  return {
    m: ctx.messages,
    language: ctx.language,
    setLanguage: ctx.setLanguage,
    locale,
    direction,
  };
}

/** Localized label for a workflow state: the board lane headers, the
 *  task dialog's status picker, and the list view's state badge all
 *  share it so a state reads the same everywhere. */
export function laneLabel(m: Messages, lane: WorkflowState): string {
  switch (lane) {
    case "backlog":
      return m.board.backlogLane;
    case "todo":
      return m.board.todoLane;
    case "in_progress":
      return m.board.inProgressLane;
    case "review":
      return m.board.reviewLane;
    case "done":
      return m.board.doneLane;
    case "cancelled":
      return m.board.cancelledLane;
  }
}
