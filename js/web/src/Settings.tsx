import { Dialog } from "@kobalte/core/dialog";
import { DropdownMenu } from "./DropdownMenu.tsx";
import { SegmentedControl } from "@kobalte/core/segmented-control";
import { Switch } from "@kobalte/core/switch";
import {
  createEffect,
  createSignal,
  For,
  onSettled,
  Show,
} from "solid-js";
import { deriveLogin } from "@monoplan/core/wasm";
import { api, ApiError, type Device } from "./api.ts";
import { ConfirmDialog } from "./ConfirmDialog.tsx";
import { formatFileSize } from "./fileFormat.ts";
import { exportDocJson, exportSlug } from "./nav.tsx";
import type { DocEntry, DocsLayer } from "./sync/docs.ts";
import crossSvg from "./icons/cross.svg?raw";
import dotsVerticalSvg from "./icons/dots-vertical.svg?raw";
import globeSvg from "./icons/globe.svg?raw";
import laptopSvg from "./icons/laptop.svg?raw";
import mobileSvg from "./icons/mobile.svg?raw";
import questionMarkCircledSvg from "./icons/question-mark-circled.svg?raw";
import type { Session } from "./Login.tsx";
import { useAppI18n } from "./i18n.tsx";
import { closeToItems, trackOverlay } from "./overlay.ts";
import type { ThemePreference } from "./theme.ts";
import {
  setTimeFormatPref,
  timeFormatPref,
  type TimeFormatPreference,
} from "./format.tsx";
import { listCountsPref, setListCountsPref } from "./listCounts.ts";
import { miniCalendarShown, setMiniCalendarShown } from "./MiniCalendar.tsx";
import {
  navAssignedShown,
  navCalendarShown,
  navFilesShown,
  setNavAssignedShown,
  setNavCalendarShown,
  setNavFilesShown,
} from "./navEntries.ts";

type Section = "general" | "account" | "devices";

function DeviceNameEditor(props: {
  name: string;
  onSave: (name: string) => Promise<boolean>;
  onDone: () => void;
}) {
  const [value, setValue] = createSignal(() => props.name);
  const [saving, setSaving] = createSignal(false);
  let inputRef!: HTMLInputElement;
  let cancelled = false;

  onSettled(() => {
    inputRef.focus();
    inputRef.select();
  });

  const commit = async () => {
    if (cancelled || saving()) return;
    const name = value().trim();
    if (!name) {
      inputRef.focus();
      return;
    }
    if (name === props.name) {
      props.onDone();
      return;
    }
    setSaving(true);
    if (await props.onSave(name)) props.onDone();
    else {
      setSaving(false);
      inputRef.focus();
    }
  };

  return (
    <form
      class="device-rename-form"
      onSubmit={(e) => {
        e.preventDefault();
        void commit();
      }}
    >
      <input
        ref={inputRef}
        class="device-rename-input"
        value={value()}
        disabled={saving()}
        onInput={(e) => setValue(e.currentTarget.value)}
        onBlur={() => void commit()}
        onKeyDown={(e) => {
          if (e.key !== "Escape") return;
          e.preventDefault();
          e.stopPropagation();
          cancelled = true;
          props.onDone();
        }}
      />
    </form>
  );
}

export function Settings(props: {
  open: boolean;
  onOpenChange: (b: boolean) => void;
  /** Bumped by an opener that wants the General section (the sidebar's
   *  "Customise sidebar"); any other open keeps the section last seen. */
  generalRequest: number;
  themePref: ThemePreference;
  onThemeChange: (pref: ThemePreference) => void;
  session: Session;
  logout: () => void;
  /** The server has deleted the account (`DELETE /api/account`); the
   *  owner drops to a fresh anonymous session and wipes local state. */
  onAccountDeleted: () => void;
  /** Every open doc, for the delete-account dialog's export list. */
  docs: DocsLayer;
}) {
  const { m, language, setLanguage, locale } = useAppI18n();
  trackOverlay(() => props.open);
  const [section, setSection] = createSignal<Section>("general");
  createEffect(
    () => props.generalRequest,
    () => {
      setSection("general");
    },
  );
  const [devices, setDevices] = createSignal<Device[] | null>(null);
  const [devicesError, setDevicesError] = createSignal<string | null>(null);
  const [devicesLoading, setDevicesLoading] = createSignal(false);
  const [revoking, setRevoking] = createSignal<ReadonlySet<string>>(new Set());
  const [editingDeviceId, setEditingDeviceId] = createSignal<string | null>(null);

  // Account deletion (spec/auth.md §Account deletion): gated on the
  // typed email and the password, which the server re-verifies. The
  // dialog lists every open workspace with an export button, so a copy
  // can be taken before confirming; nothing is forced.
  const [deleteOpen, setDeleteOpenRaw] = createSignal(false);
  const [deleteEmail, setDeleteEmail] = createSignal("");
  const [deletePassword, setDeletePassword] = createSignal("");
  const [deleteBusy, setDeleteBusy] = createSignal(false);
  const [deleteError, setDeleteError] = createSignal<string | null>(null);
  let deleteEmailRef: HTMLInputElement | undefined;
  const setDeleteOpen = (open: boolean) => {
    if (deleteBusy()) return;
    if (open) {
      setDeleteEmail("");
      setDeletePassword("");
      setDeleteError(null);
    }
    setDeleteOpenRaw(open);
  };
  const accountEmail = (): string =>
    props.session.anonymous ? "" : (props.session.email ?? "");
  const deleteEmailMatches = () =>
    deleteEmail().trim().toLowerCase() === accountEmail().trim().toLowerCase();
  const deleteReady = () =>
    deleteEmailMatches() && deletePassword().length > 0 && !deleteBusy();
  const docLabel = (entry: DocEntry): string =>
    entry.home
      ? m().nav.personal
      : (entry.app.state.settings.docName ?? m().nav.untitledDoc);

  async function deleteAccount() {
    if (!deleteReady()) return;
    setDeleteBusy(true);
    setDeleteError(null);
    try {
      const email = accountEmail();
      const pre = await api.prelogin(email);
      const derived = deriveLogin(
        deletePassword(),
        pre.master_salt,
        pre.kdf_params.m_kib,
        pre.kdf_params.t,
        pre.kdf_params.p,
      );
      await api.deleteAccount({ current_auth_secret: derived.authSecret });
    } catch (e) {
      setDeleteBusy(false);
      if (e instanceof ApiError && e.status === 401) {
        setDeleteError(m().settings.deleteAccountWrongPassword);
      } else {
        console.error("delete account failed:", e);
        setDeleteError(m().settings.deleteAccountFailed);
      }
      return;
    }
    setDeleteBusy(false);
    setDeleteOpenRaw(false);
    props.onAccountDeleted();
  }

  async function renameDevice(id: string, name: string): Promise<boolean> {
    setDevicesError(null);
    try {
      await api.renameDevice(id, name);
      setDevices((prev) =>
        prev?.map((d) => (d.id === id ? { ...d, name } : d)) ?? prev,
      );
      return true;
    } catch (e) {
      setDevicesError(
        e instanceof Error ? e.message : m().settings.failedToRenameDevice,
      );
      return false;
    }
  }

  async function revokeDevice(id: string) {
    setDevicesError(null);
    setRevoking((prev) => new Set(prev).add(id));
    try {
      await api.deleteDevice(id);
      setDevices((prev) => (prev ? prev.filter((d) => d.id !== id) : prev));
    } catch (e) {
      setDevicesError(
        e instanceof Error ? e.message : m().settings.failedToRevokeDevice,
      );
    } finally {
      setRevoking((prev) => {
        const next = new Set(prev);
        next.delete(id);
        return next;
      });
    }
  }

  async function loadDevices() {
    setDevicesError(null);
    setDevicesLoading(true);
    try {
      const res = await api.listDevices();
      setDevices(res.devices);
    } catch (e) {
      setDevicesError(
        e instanceof Error ? e.message : m().settings.failedToLoadDevices,
      );
    } finally {
      setDevicesLoading(false);
    }
  }

  // Attachment storage for the Account section (spec/attachments.md
  // §Routes): the pooled figures come with the file list of any doc the
  // account owns, and it always owns its Home doc. Read each time the
  // section is entered; a failed read (offline) keeps the last figures.
  const [storage, setStorage] = createSignal<{ used: number; limit: number } | null>(null);
  createEffect(
    () =>
      !props.open || section() !== "account" || props.session.anonymous
        ? null
        : props.session.primaryDocId,
    (docId) => {
      if (docId === null) return;
      void api.listFiles(docId).then(
        (res) => {
          if (res.used_bytes != null && res.limit_bytes != null) {
            setStorage({ used: res.used_bytes, limit: res.limit_bytes });
          }
        },
        (e) => console.error("storage usage failed:", e),
      );
    },
  );

  // Refetch every time the Devices section is entered while authenticated.
  // `devicesLoading` is read in the (untracked) apply — it's a guard
  // against stomping an in-flight fetch, not a trigger; tracking it would
  // self-loop when loadDevices flips it back to false.
  createEffect(
    () => props.open && section() === "devices" && !props.session.anonymous,
    (entered) => {
      if (entered && !devicesLoading()) {
        void loadDevices();
      }
    },
  );

  return (
    <>
    <Dialog open={props.open} onOpenChange={props.onOpenChange} modal>
      <Dialog.Portal>
        <Dialog.Overlay class="dialog-overlay" />
        <div class="dialog-positioner">
          <Dialog.Content class="settings-dialog" onCloseAutoFocus={closeToItems}>
            <aside class="settings-sidebar">
              <button
                type="button"
                class="settings-nav-item"
                data-active={section() === "general" ? "" : undefined}
                onClick={() => setSection("general")}
              >
                {m().settings.general}
              </button>
              <button
                type="button"
                class="settings-nav-item"
                data-active={section() === "account" ? "" : undefined}
                onClick={() => setSection("account")}
              >
                {m().settings.account}
              </button>
              <button
                type="button"
                class="settings-nav-item"
                data-active={section() === "devices" ? "" : undefined}
                onClick={() => setSection("devices")}
              >
                {m().settings.devices}
              </button>
            </aside>
            <section class="settings-content">
              <Dialog.CloseButton
                class="icon-button settings-close"
                aria-label={m().common.close}
                innerHTML={crossSvg}
              />
              <Show when={section() === "general"}>
                <h2 class="settings-section-title">{m().settings.general}</h2>
                <div class="settings-group">
                  <div class="settings-row">
                    <div class="settings-row-label">{m().settings.language}</div>
                    <SegmentedControl
                      class="theme-segmented"
                      aria-label={m().settings.language}
                      value={language()}
                      onChange={(value) => setLanguage(value as "es" | "en")}
                    >
                      <SegmentedControl.Indicator class="theme-segment-indicator" />
                      <SegmentedControl.Item value="es" class="theme-segment">
                        <SegmentedControl.ItemInput />
                        <SegmentedControl.ItemControl class="theme-segment-control">
                          <SegmentedControl.ItemLabel>
                            {m().settings.languageSpanish}
                          </SegmentedControl.ItemLabel>
                        </SegmentedControl.ItemControl>
                      </SegmentedControl.Item>
                      <SegmentedControl.Item value="en" class="theme-segment">
                        <SegmentedControl.ItemInput />
                        <SegmentedControl.ItemControl class="theme-segment-control">
                          <SegmentedControl.ItemLabel>
                            {m().settings.languageEnglish}
                          </SegmentedControl.ItemLabel>
                        </SegmentedControl.ItemControl>
                      </SegmentedControl.Item>
                    </SegmentedControl>
                  </div>
                  <div class="settings-row">
                    <div class="settings-row-label">{m().settings.theme}</div>
                    <SegmentedControl
                      class="theme-segmented"
                      aria-label={m().settings.theme}
                      value={props.themePref}
                      onChange={(value) =>
                        props.onThemeChange(value as ThemePreference)
                      }
                    >
                      <SegmentedControl.Indicator class="theme-segment-indicator" />
                      <SegmentedControl.Item value="auto" class="theme-segment">
                        <SegmentedControl.ItemInput />
                        <SegmentedControl.ItemControl class="theme-segment-control">
                          <SegmentedControl.ItemLabel>
                            {m().settings.auto}
                          </SegmentedControl.ItemLabel>
                        </SegmentedControl.ItemControl>
                      </SegmentedControl.Item>
                      <SegmentedControl.Item value="light" class="theme-segment">
                        <SegmentedControl.ItemInput />
                        <SegmentedControl.ItemControl
                          class="theme-segment-control"
                          aria-label={m().settings.light}
                        >
                          <SunIcon />
                        </SegmentedControl.ItemControl>
                      </SegmentedControl.Item>
                      <SegmentedControl.Item value="dark" class="theme-segment">
                        <SegmentedControl.ItemInput />
                        <SegmentedControl.ItemControl
                          class="theme-segment-control"
                          aria-label={m().settings.dark}
                        >
                          <MoonIcon />
                        </SegmentedControl.ItemControl>
                      </SegmentedControl.Item>
                    </SegmentedControl>
                  </div>
                  <div class="settings-row">
                    <div class="settings-row-label">{m().settings.timeFormat}</div>
                    <SegmentedControl
                      class="theme-segmented"
                      aria-label={m().settings.timeFormat}
                      value={timeFormatPref()}
                      onChange={(value) =>
                        setTimeFormatPref(value as TimeFormatPreference)
                      }
                    >
                      <SegmentedControl.Indicator class="theme-segment-indicator" />
                      <SegmentedControl.Item value="auto" class="theme-segment">
                        <SegmentedControl.ItemInput />
                        <SegmentedControl.ItemControl class="theme-segment-control">
                          <SegmentedControl.ItemLabel>
                            {m().settings.auto}
                          </SegmentedControl.ItemLabel>
                        </SegmentedControl.ItemControl>
                      </SegmentedControl.Item>
                      <SegmentedControl.Item value="12h" class="theme-segment">
                        <SegmentedControl.ItemInput />
                        <SegmentedControl.ItemControl class="theme-segment-control">
                          <SegmentedControl.ItemLabel>
                            {m().settings.timeFormat12}
                          </SegmentedControl.ItemLabel>
                        </SegmentedControl.ItemControl>
                      </SegmentedControl.Item>
                      <SegmentedControl.Item value="24h" class="theme-segment">
                        <SegmentedControl.ItemInput />
                        <SegmentedControl.ItemControl class="theme-segment-control">
                          <SegmentedControl.ItemLabel>
                            {m().settings.timeFormat24}
                          </SegmentedControl.ItemLabel>
                        </SegmentedControl.ItemControl>
                      </SegmentedControl.Item>
                    </SegmentedControl>
                  </div>
                </div>
                {/* What the sidebar shows: all device preferences. */}
                <h3 class="settings-group-title">{m().settings.sidebar}</h3>
                <div class="settings-group">
                  <div class="settings-row">
                    <div class="settings-row-label">
                      {m().settings.showListCounts}
                    </div>
                    <Switch
                      class="settings-switch"
                      aria-label={m().settings.showListCounts}
                      checked={listCountsPref()}
                      onChange={(checked) => setListCountsPref(checked)}
                    >
                      <Switch.Input class="settings-switch-input" />
                      <Switch.Control class="settings-switch-control">
                        <Switch.Thumb class="settings-switch-thumb" />
                      </Switch.Control>
                    </Switch>
                  </div>
                  <div class="settings-row">
                    <div class="settings-row-label">
                      {m().settings.showMiniCalendar}
                    </div>
                    <Switch
                      class="settings-switch"
                      aria-label={m().settings.showMiniCalendar}
                      checked={miniCalendarShown()}
                      onChange={(checked) => setMiniCalendarShown(checked)}
                    >
                      <Switch.Input class="settings-switch-input" />
                      <Switch.Control class="settings-switch-control">
                        <Switch.Thumb class="settings-switch-thumb" />
                      </Switch.Control>
                    </Switch>
                  </div>
                  <div class="settings-row">
                    <div class="settings-row-label">
                      {m().settings.showCalendar}
                    </div>
                    <Switch
                      class="settings-switch"
                      aria-label={m().settings.showCalendar}
                      checked={navCalendarShown()}
                      onChange={(checked) => setNavCalendarShown(checked)}
                    >
                      <Switch.Input class="settings-switch-input" />
                      <Switch.Control class="settings-switch-control">
                        <Switch.Thumb class="settings-switch-thumb" />
                      </Switch.Control>
                    </Switch>
                  </div>
                  <div class="settings-row">
                    <div class="settings-row-label">
                      {m().settings.showAssigned}
                    </div>
                    <Switch
                      class="settings-switch"
                      aria-label={m().settings.showAssigned}
                      checked={navAssignedShown()}
                      onChange={(checked) => setNavAssignedShown(checked)}
                    >
                      <Switch.Input class="settings-switch-input" />
                      <Switch.Control class="settings-switch-control">
                        <Switch.Thumb class="settings-switch-thumb" />
                      </Switch.Control>
                    </Switch>
                  </div>
                  <div class="settings-row">
                    <div class="settings-row-label">
                      {m().settings.showFiles}
                    </div>
                    <Switch
                      class="settings-switch"
                      aria-label={m().settings.showFiles}
                      checked={navFilesShown()}
                      onChange={(checked) => setNavFilesShown(checked)}
                    >
                      <Switch.Input class="settings-switch-input" />
                      <Switch.Control class="settings-switch-control">
                        <Switch.Thumb class="settings-switch-thumb" />
                      </Switch.Control>
                    </Switch>
                  </div>
                </div>
              </Show>
              <Show when={section() === "account"}>
                <h2 class="settings-section-title">{m().settings.account}</h2>
                <Show
                  when={props.session.anonymous}
                  fallback={
                    <div class="settings-group">
                      <div class="settings-row">
                        <div class="settings-row-label">{m().settings.email}</div>
                        <div class="settings-row-value">
                          {props.session.email}
                        </div>
                      </div>
                      <div class="settings-row">
                        <div class="settings-row-label">{m().settings.storage}</div>
                        <div class="settings-row-value">
                          <Show when={storage()} fallback="—">
                            {(s) => (
                              <>
                                {m().settings.storageUsed(
                                  formatFileSize(s().used, locale()),
                                  formatFileSize(s().limit, locale()),
                                )}
                              </>
                            )}
                          </Show>
                        </div>
                      </div>
                      <div class="settings-row">
                        <button
                          type="button"
                          class="settings-logout"
                          onClick={() => props.logout()}
                        >
                          {m().nav.logOut}
                        </button>
                      </div>
                    </div>
                  }
                >
                  <div class="settings-group">
                    <div class="settings-row">
                      <div class="settings-row-value">{m().settings.localOnlyAccount}</div>
                    </div>
                  </div>
                </Show>
                {/* Danger zone: its own heading and group under Account,
                    so the destructive action never sits beside Sign out. */}
                <Show when={!props.session.anonymous}>
                  <h2 class="settings-section-title settings-danger-title">
                    {m().settings.dangerZone}
                  </h2>
                  <div class="settings-group">
                    <div class="settings-row settings-row-danger">
                      <div class="settings-row-label">
                        {m().settings.deleteAccountHint}
                      </div>
                      <button
                        type="button"
                        class="settings-logout settings-danger"
                        onClick={() => setDeleteOpen(true)}
                      >
                        {m().settings.deleteAccount}
                      </button>
                    </div>
                  </div>
                </Show>
              </Show>
              <Show when={section() === "devices"}>
                <h2 class="settings-section-title">{m().settings.devices}</h2>
                <Show
                  when={!props.session.anonymous}
                  fallback={
                    <div class="settings-group">
                      <div class="settings-row">
                        <div class="settings-row-value">{m().settings.loginToSeeDevices}</div>
                      </div>
                    </div>
                  }
                >
                  <Show when={devicesLoading() && devices() === null}>
                    <div class="settings-group">
                      <div class="settings-row">
                        <div class="settings-row-value">{m().common.loading}</div>
                      </div>
                    </div>
                  </Show>
                  <Show when={devicesError()}>
                    <div class="settings-group">
                      <div class="settings-row">
                        <div class="settings-row-value">{devicesError()}</div>
                      </div>
                    </div>
                  </Show>
                  <Show when={devices()}>
                    <ul class="device-list settings-group">
                      <For each={[...devices()!].sort((a, b) => b.last_seen_at - a.last_seen_at)}>
                        {(d) => (
                          <li class="device-row">
                            <span class="device-kind-icon" innerHTML={deviceKindSvg(d.kind)} />
                            <div class="device-row-main">
                              <div class="device-name">
                                <Show
                                  when={editingDeviceId() === d.id}
                                  fallback={<span>{d.name}</span>}
                                >
                                  <DeviceNameEditor
                                    name={d.name}
                                    onSave={(name) => renameDevice(d.id, name)}
                                    onDone={() => setEditingDeviceId(null)}
                                  />
                                </Show>
                                <Show when={d.id === props.session.deviceId}>
                                  <span class="device-current-tag">
                                    {m().settings.thisDevice}
                                  </span>
                                </Show>
                              </div>
                              <div class="device-meta">
                                {m().settings.lastSeen} {formatRelative(d.last_seen_at, locale())}
                                <Show when={d.last_seen_ip}>
                                  {" · "}
                                  {d.last_seen_ip}
                                </Show>
                              </div>
                            </div>
                            <Show when={editingDeviceId() !== d.id}>
                              <DropdownMenu placement="bottom-end" gutter={4}>
                                <DropdownMenu.Trigger
                                  class="icon-button"
                                  aria-label={`${m().settings.deviceActions}: ${d.name}`}
                                  innerHTML={dotsVerticalSvg}
                                />
                                <DropdownMenu.Portal>
                                  <DropdownMenu.Content class="dropdown-menu-content device-menu-content">
                                    <DropdownMenu.Item
                                      class="dropdown-menu-item"
                                      onSelect={() => {
                                        // Let the menu close and restore focus before
                                        // replacing its trigger with the rename input.
                                        requestAnimationFrame(() =>
                                          setEditingDeviceId(d.id),
                                        );
                                      }}
                                    >
                                      {m().settings.renameDevice}
                                    </DropdownMenu.Item>
                                    <Show when={d.id !== props.session.deviceId}>
                                      <DropdownMenu.Separator class="dropdown-menu-separator" />
                                      <DropdownMenu.Item
                                        class="dropdown-menu-item device-menu-revoke"
                                        disabled={revoking().has(d.id)}
                                        onSelect={() => {
                                          if (
                                            window.confirm(
                                              m().settings.revokeDeviceConfirm(d.name),
                                            )
                                          ) {
                                            void revokeDevice(d.id);
                                          }
                                        }}
                                      >
                                        {revoking().has(d.id)
                                          ? m().settings.revoking
                                          : m().settings.revoke}
                                      </DropdownMenu.Item>
                                    </Show>
                                  </DropdownMenu.Content>
                                </DropdownMenu.Portal>
                              </DropdownMenu>
                            </Show>
                          </li>
                        )}
                      </For>
                    </ul>
                  </Show>
                </Show>
              </Show>
            </section>
          </Dialog.Content>
        </div>
      </Dialog.Portal>
    </Dialog>
      <ConfirmDialog
        open={deleteOpen()}
        onOpenChange={setDeleteOpen}
        title={m().settings.deleteAccountTitle}
        message={m().settings.deleteAccountConfirm}
        confirmLabel={
          deleteBusy() ? m().settings.deletingAccount : m().settings.deleteAccount
        }
        confirmDisabled={!deleteReady()}
        initialFocus={() => deleteEmailRef}
        onConfirm={() => void deleteAccount()}
      >
        <p class="confirm-dialog-prompt">{m().settings.deleteAccountExportHint}</p>
        <ul class="delete-account-docs">
          <For each={props.docs.docs()}>
            {(entry) => (
              <li class="delete-account-doc">
                <span class="delete-account-doc-name">{docLabel(entry)}</span>
                <button
                  type="button"
                  class="settings-logout delete-account-export"
                  onClick={() => {
                    if (!exportDocJson(entry.app, exportSlug(docLabel(entry)))) {
                      setDeleteError(m().nav.exportFailed);
                    }
                  }}
                >
                  {m().nav.exportJson}
                </button>
              </li>
            )}
          </For>
        </ul>
        <label class="confirm-dialog-prompt" for="delete-account-email">
          {m().settings.deleteAccountTypeEmail(accountEmail())}
        </label>
        <input
          ref={deleteEmailRef}
          id="delete-account-email"
          class="name-dialog-input"
          type="email"
          autocomplete="off"
          spellcheck="false"
          value={deleteEmail()}
          onInput={(e) => setDeleteEmail(e.currentTarget.value)}
        />
        <label class="confirm-dialog-prompt delete-account-password-label" for="delete-account-password">
          {m().settings.deleteAccountPassword}
        </label>
        <input
          id="delete-account-password"
          class="name-dialog-input"
          type="password"
          autocomplete="current-password"
          value={deletePassword()}
          onInput={(e) => setDeletePassword(e.currentTarget.value)}
          onKeyDown={(e) => {
            if (e.key === "Enter" && deleteReady()) {
              e.preventDefault();
              void deleteAccount();
            }
          }}
        />
        <Show when={deleteError()}>
          <p class="name-dialog-error">{deleteError()}</p>
        </Show>
      </ConfirmDialog>
    </>
  );
}

/** Radix icon for a `Device.kind`: the browser client is a globe, native
 *  desktop platforms a laptop, phones a handset; anything this build
 *  does not know is a question mark rather than a wrong guess. */
function deviceKindSvg(kind: string): string {
  switch (kind) {
    case "web":
      return globeSvg;
    case "macos":
    case "linux":
    case "windows":
      return laptopSvg;
    case "ios":
    case "android":
      return mobileSvg;
    default:
      return questionMarkCircledSvg;
  }
}

function SunIcon() {
  return (
    <svg
      width="14"
      height="14"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <circle cx="12" cy="12" r="4" />
      <path d="M12 2v2M12 20v2M4.93 4.93l1.41 1.41M17.66 17.66l1.41 1.41M2 12h2M20 12h2M4.93 19.07l1.41-1.41M17.66 6.34l1.41-1.41" />
    </svg>
  );
}

function MoonIcon() {
  return (
    <svg
      width="14"
      height="14"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z" />
    </svg>
  );
}

function formatRelative(ms: number, locale: string): string {
  const diffSec = Math.round((Date.now() - ms) / 1000);
  if (locale.startsWith("es")) return formatRelativeEs(ms, diffSec);
  return formatRelativeEn(ms, diffSec);
}

function formatRelativeEs(ms: number, diffSec: number): string {
  if (diffSec < 60) return "ahora mismo";
  if (diffSec < 3600) {
    const m = Math.floor(diffSec / 60);
    return `hace ${m} min`;
  }
  if (diffSec < 86400) {
    const h = Math.floor(diffSec / 3600);
    return `hace ${h} h`;
  }
  if (diffSec < 86400 * 7) {
    const d = Math.floor(diffSec / 86400);
    return `hace ${d} día${d === 1 ? "" : "s"}`;
  }
  return new Date(ms).toISOString().slice(0, 10);
}

function formatRelativeEn(ms: number, diffSec: number): string {
  if (diffSec < 60) return "Just now";
  if (diffSec < 3600) {
    const m = Math.floor(diffSec / 60);
    return `${m} minute${m === 1 ? "" : "s"} ago`;
  }
  if (diffSec < 86400) {
    const h = Math.floor(diffSec / 3600);
    return `${h} hour${h === 1 ? "" : "s"} ago`;
  }
  if (diffSec < 86400 * 7) {
    const d = Math.floor(diffSec / 86400);
    return `${d} day${d === 1 ? "" : "s"} ago`;
  }
  return new Date(ms).toISOString().slice(0, 10);
}

