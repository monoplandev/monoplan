# Auth

## HTTP endpoints

```
POST   /api/account/signup
POST   /api/account/prelogin           (returns salt(s) for an email)
POST   /api/account/login              (password path)
POST   /api/account/recover            (recovery-code path; gated by recovery_auth_secret)
POST   /api/account/logout             (authed; revokes calling device + clears cookie)
POST   /api/account/password/change    (change password, authed by device token + current_auth_secret; `new_doc_keys` names exactly the primary doc)
POST   /api/account/password/reset     (set new password, authed by recovery_session_token)
GET    /api/account/storage            (authed; attachment allowance and use, `attachments.md` §Routes)
DELETE /api/account                    (delete the account; authed by device token + `current_auth_secret`; see §Account deletion)
GET    /api/devices                    (list current account's devices: name, kind, last_seen_at, last_seen_ip)
POST   /api/devices                    (register a new device: `{ name, kind }`)
PATCH  /api/devices/:device_id         (rename a device)
DELETE /api/devices/:device_id
GET    /api/docs                       (authed; `{ primary_doc_id, memberships }` in the login shape)
POST   /api/docs                       (authed; create a doc the account owns: `{ wrapped_dek, wrapped_dek_nonce }` → `{ doc_id }`)
POST   /api/docs/:doc_id/invites       (authed, owner only; issue a sharing link: `{ invite_id, wrapped_dek, wrapped_dek_nonce, expires_in_secs? }` → `{ invite_id, expires_at }`; 403 on the primary doc)
GET    /api/docs/:doc_id/invites       (authed, owner only; issued links)
DELETE /api/docs/:doc_id/invites/:id   (authed, owner only; revoke)
GET    /api/docs/:doc_id/members       (authed, any member; `{ members: [{ account_id, email, role, added_at }] }`)
GET    /api/invites/:invite_id         (unauthenticated; `{ doc_id, wrapped_dek, wrapped_dek_nonce, expires_at, inviter_hint }`; 404 unknown / revoked, 410 expired / used)
POST   /api/invites/:invite_id/accept  (authed; `{ wrapped_dek, wrapped_dek_nonce }` (a Home-DEK wrap) → `{ doc_id }`; 410 spent, 409 already a member)
```

Sharing links (`sharing-plan.md` §Invites): the link's fragment secret never reaches the server. `invite_id` is an HKDF subkey of it (the server's lookup key, one-way) and the wrap is under a second subkey, so the unauthenticated fetch hands out nothing a holder of the id could use without the secret. Accept consumes the invite and inserts the `doc_members` row in one transaction (single use).

`POST /api/docs` is pure key management: the client generates the doc's DEK, wraps it under its **Home DEK** (the primary doc's DEK, which is the account key — `encryption.md`), and the server mints the doc id plus an `owner` row in `doc_members` carrying that wrap. No password or recovery wrap is involved: password change, reset and recovery only ever re-wrap the Home DEK, and a client that holds the Home DEK opens this wrap itself. The doc's history begins with the first `PushUpdates` after `OpenDoc`.

**Who has an account (decided 2026-12-28; no plan logic built).** There is no free account on the hosted service. The kinds of user are:

- **Offline**: no account and no server. One local workspace (§One workspace per accountless install), no sync, sharing or attachments. Free.
- **Trial** (hosted): an account that has not paid yet.
- **Paid** (hosted): an account on a lifetime plan.
- **Self-hosted**: an account on someone's own server. Free, with no trial or paid state; its limits are whatever the operator configures.

The server does not yet tell trial from paid. What it has is a storage limit per account, set by the operator (`attachments.md` "Quota", built 2026-12-29), so a paid account can be given more than the server's default. What a trial allows, how long it lasts and what happens when it ends are not decided.

**Workspace cap (built 2026-11-12).** An account may own at most `max_workspaces` docs, Home included (server config `max_workspaces`, env `MONOPLAN_MAX_WORKSPACES`, default 25). At the cap `POST /api/docs` answers 403 `workspace_limit`; the count (active `owner` rows) and the insert share one transaction. Docs the account only joined do not count, so accepting an invite is never refused by it, and lowering the value leaves existing docs alone. It is an abuse guard, not a pricing lever: no client reads the number, they surface the server's message.

WebSocket upgrade: `GET /api/sync` with `Authorization: Bearer <device_token>` (CLI) or the `monoplan_device` cookie (web). Server validates on upgrade; the connection is bound to `(account_id, device_id)` for its lifetime. No per-message auth; instead a revoke (logout, `DELETE /api/devices/:id`, account deletion) closes the device's live sockets with code `4401` (`sync-protocol.md` §Revocation). (Frame encoding + version handshake: see `sync-protocol.md`.)

All HTTP request and response bodies are JSON (`Content-Type: application/json`); byte fields (`*_salt`, `*_secret`, `wrapped_dek*`) are standard base64 strings. The WS path is MessagePack: see `architecture.md` §Wire encoding for why the two differ. A body the server cannot parse, including invalid base64 in a byte field or a wrong `Content-Type`, is a `400 bad_request` in the usual error envelope.

## Token model

- Opaque random 32-byte token, hex-encoded. Stored server-side as `auth_token_hash` (SHA-256 is sufficient — the token is already high-entropy).
- Every registering call (`signup`, `login` with `register_device`, `password/reset`, `POST /devices`) carries a `name` and a `kind`; both are client-reported free text the server stores verbatim and requires non-empty. `kind` is what sort of client registered, so device lists can show an icon: `web` for the browser client (the installed PWA is still `web`); a native app reports its host platform, `macos` / `linux` / `windows` / `ios` / `android`. The CLI is the desktop app's front door and reports the host platform, not `cli`. There is no online/connected flag; presence is not tracked here.
- Issued per-device on registration. Forever-lived. Revocable via `DELETE /api/devices/:id` (or `POST /api/account/logout` for the calling device).
- Every authed request (HTTP and WS upgrade) bumps the device's `last_seen_at` and overwrites `last_seen_ip` with the client address: leftmost `X-Forwarded-For` (Caddy sets it), else `X-Real-IP`, else the TCP peer. One IP per device, no history; it is deleted with the row on revoke. Surfaced only to the account owner via `GET /api/devices` so they can spot a device they do not recognise.
- Same token, two transports: CLI sends `Authorization: Bearer <token>`; web receives an HttpOnly cookie and never touches the token from JS.

Forever tokens in both threat models. A compromised CLI host hands the attacker the DEK from keychain anyway; a browser owned by XSS already drives the live session and can re-derive everything from local crypto state. Splitting into short access + long refresh shrinks the XSS exposure window but doesn't change what an active payload can reach. Single tier for now; revisit when there's a re-auth boundary that crypto state actually depends on.

### Web (cookie transport)

- Token-issuing endpoints (`signup`, `login`, `password/reset`, `POST /devices`) attach `Set-Cookie: monoplan_device=<token>; HttpOnly; Secure; SameSite=Strict; Path=/; Max-Age=34560000` alongside the response body. Body keeps the token because the CLI consumes it; web ignores the body's token field and trusts the cookie. `Max-Age` is 400 days — the browser-honoured maximum (Chrome/Firefox/Safari clamp longer values). The token is forever-lived, so the cookie should persist as long as browsers allow; a *session* cookie (no `Max-Age`) is discarded by mobile Safari/WebKit on backgrounded-tab memory reclaim, silently de-authing the client while the server session is still valid.
- `DeviceAuth` extractor and the WS upgrade try `Authorization: Bearer` first, fall back to the `monoplan_device` cookie. CLI is unaffected.
- `POST /api/account/logout` (authed): revokes the calling device's token server-side and emits `Set-Cookie: monoplan_device=; Max-Age=0`. `DELETE /api/devices/:id` retains its existing semantics (revoke any device by id) and does not touch cookies.
- Web bundle and API must share registrable domain (`SameSite=Strict` permits same-site cross-origin, e.g. `app.monoplan.io` → `api.monoplan.io`). Self-hosted instances serve their own bundle from their own domain; we do not support one web bundle pointed at arbitrary remote APIs.
- CSRF mitigation: `SameSite=Strict`. No double-submit token currently.

## Account model

- One account per email. The server normalises every submitted email (trim + lowercase, no provider-specific rewrites) before lookup or insert, so casing and stray whitespace never produce a duplicate account or an "unknown email" on a second device. Clients send what the user typed.
- Password is the master key for E2EE. The server **never** sees it in any form from which the KEK could be derived.
- **Email verification is not part of the self-hosted flow.** Email is just an account identifier; self-hosters must be able to run without an SMTP dependency. A future SaaS deployment can layer verification on top — the core auth flow stays identical, with signup/login gated on a `verified_at` column populated by a verification round-trip.

## Password handling — never sent in plaintext

**Invariant: the raw password never leaves the client, ever.** A server that sees the password (request body, log line, heap dump, malicious admin) has the salt too and can derive the KEK → unwrap DEK → decrypt everything. Any path that lets plaintext password reach the server breaks E2EE entirely. TLS does not protect against this — TLS terminates at the server, which then has plaintext in memory.

Client-side derivation (one Argon2id pass, two HKDF splits):

```
master       = Argon2id(password, master_salt)
kek          = HKDF(master, info = "monoplan/kek/v1")
auth_secret  = HKDF(master, info = "monoplan/auth/v1")
```

- `kek` is used to wrap/unwrap the DEK. **Never leaves the client.**
- `auth_secret` is sent to the server as the login credential. HKDF is one-way, so possession of `auth_secret` reveals neither `master` nor `kek`.

Server-side:

- Stores `password_hash = SHA-256(auth_secret)` and `password_salt = master_salt`.
- On login: client posts `auth_secret`; server SHA-256s and compares. SHA-256 is enough server-side because `auth_secret` already has Argon2id cost baked in; no rainbow-table risk.
- A DB leak yields `password_hash`, not `auth_secret` → not directly usable to log in.

## Password rules

Minimum length **10 characters**, no composition rules. Client-enforced at every entry point (signup, password change, recovery reset) — the server never sees the password, so it cannot enforce this; the password is the KEK and weak input means weak crypto.

## Login is two-step

Client cannot derive `auth_secret` without the salt. Standard pattern:

1. `POST /api/account/prelogin { email }` → server returns `{ password_salt, kdf_params }`, or **404 if email unknown**. We accept that this leaks account existence: signup (duplicate-email rejection) and recovery already leak the same bit, so faking a deterministic dummy salt here would be theatre while costing every typo'd-email attempt a full client-side Argon2id pass. Defence is rate-limiting (per-IP + per-email backoff), not response shaping. Revisit only if Monoplan ever holds data where "is X a user" is itself sensitive.
   The web, macOS and iOS account forms are email first (2026-12-02) and lean on this bit: they ask for the email alone, call prelogin, and show the password step as a sign-in (200) or as a new account (404 `not_found`; any other failure is shown as an error, never taken as "unknown"). The apps ask through `monoplan-ffi::account_exists`. The CLI keeps separate `auth login` / `auth signup`.
2. Client computes `master`, `kek`, `auth_secret` from the password and salt.
3. `POST /api/account/login { email, auth_secret }` → server verifies, returns `{ account_id, primary_doc_id, memberships: [{ doc_id, role, wrapped_dek, wrapped_dek_nonce }], recovery_present, device? }` (`device` only if registering this client as a device in the same call; otherwise client follows up with `POST /api/devices`). One membership per doc the account can open; the DEK is per doc (`encryption.md`).
4. Client unwraps the primary membership (`doc_id == primary_doc_id`) with `kek` to get the Home DEK, then unwraps every other membership's `wrapped_dek` with the Home DEK.

## Device pairing

### Device 1 (signup)
1. POST `/api/account/signup` with all the encryption material.
2. Server creates account + initial device row, returns `device_token`.

`primary_doc_id` in the request is optional. Absent, the server mints the primary doc id. Present, the server adopts it (must parse as a UUID, 400 otherwise; 409 `conflict` if a doc with that id already exists). The id grants nothing by itself: access comes from the `owner` membership row the same transaction inserts.

**Anonymous → account (web, built 2026-10-27).** The web client runs without an account from the first visit: it mints a doc id and a DEK locally and keeps the doc's encrypted op log and snapshot in IndexedDB under that id. Signing up from that state must not discard the doc, so signup *adopts* it: the anonymous DEK becomes the Home DEK (wrapped under the new password KEK and the recovery code exactly as a fresh one would be), and the request names the local doc id as `primary_doc_id`. Nothing is copied or re-encrypted; the replica's empty `server_known_vv` means the first WebSocket connect pushes the whole local history into the account's empty Home doc. The client refuses a response whose `primary_doc_id` differs from the one it asked for. Logging *in* to an existing account from an anonymous session does not merge: the server doc and the local doc are both seeded and have unrelated histories, so the anonymous doc is left behind (surfacing or exporting it first is not built yet). The macOS app does the same natively (2026-11-05): it seeds the CLI's local-only workspace when it has no profile, and its account sheet's Create Account runs the CLI's adopting signup (`mac-window-plan.md` "Accountless, natively").

**CLI (built 2026-10-27).** The CLI has the same shape: a fresh install's first doc command creates a local-only workspace (`cli.md` §No account), and `monoplan auth signup` adopts it exactly as above, sending its doc id as `primary_doc_id` and wrapping its DEK as the Home DEK. A profile with no local-only workspace (none, or an earlier account's) omits the field and seeds a fresh doc under the server's id. `login` / `recover` from a local-only workspace discard it, after saying so and asking; the CLI can at least `workspace export-json` first.

**One workspace per accountless install (decided 2026-10-28).** An anonymous web session and a CLI local-only profile hold exactly one doc, and nothing lets them create a second: the web hides "New workspace" for anonymous sessions (`onNewDoc` is null) and the CLI has no create verb outside an account. The reasons: non-Home doc ids are server-minted (`POST /api/docs`), so extra anonymous docs would need locally minted ids and a signup that adopts N docs instead of one (a new request shape or a post-signup create-and-push loop with partial-failure handling); the login-from-anonymous discard gets worse with every extra doc; and the things a second workspace is for (sharing, separating concerns across devices) need an account anyway, while lists already separate concerns inside one doc. Signup is the gate to multi-workspace. Revisit only if accountless use turns out not to be the edge case it is assumed to be.

**Web sign-out (built 2026-10-27)** is a wipe, behind a confirmation with the macOS app's wording plus a clause naming unsynced changes: it revokes the device, clears the vault and deletes the local copy of every doc (op log, snapshot, chain records, device row, prefs), then starts a fresh anonymous session. Returning to the pre-signup state is not possible once signup has adopted the doc, and a signed-out browser must not keep readable account data. Only the user's sign-out wipes; the sync runtime's auth-failure path (expired or revoked cookie) just forgets keys, so it can never destroy unsynced work.

**CLI and app sign-out** (`monoplan auth logout`, and the macOS / iOS Sign Out through `monoplan-ffi::logout`) revokes the same way since 2026-11-11: the host is stopped, `POST /api/account/logout` is sent with the bearer token, then the profile is wiped. Before that it only wiped, leaving the forever-lived token valid on the server. Best-effort like the web: an unreachable server does not block the wipe (the CLI warns; the apps do not surface it yet), and the device row then stays until revoked from another device.

### Device 2 (existing account)
1. POST `/api/account/prelogin { email }` → returns `password_salt`.
2. Client derives `master` → `kek`, `auth_secret` from password + salt.
3. POST `/api/account/login { email, auth_secret }` → returns `memberships` (one wrap per doc).
4. Client unwraps the primary membership with `kek` (Home DEK), then the rest with the Home DEK.
5. POST `/api/devices { name, kind }` → returns new `device_token`.
6. WS connect, then `Pull` with what each doc holds (an empty vector on a fresh device).

### Recovery (lost password / fresh device)
1. POST `/api/account/prelogin { email }` → `{ master_salt, recovery_salt }`.
2. Client computes `recovery_master = Argon2id(recovery_code, recovery_salt)` → `recovery_kek`, `recovery_auth_secret`.
3. POST `/api/account/recover { email, recovery_auth_secret }` → server verifies `SHA-256(recovery_auth_secret) == recovery_auth_hash`, returns `{ account_id, primary_doc_id, doc_keys: [{ doc_id, wrapped_dek, wrapped_dek_nonce }], recovery_session_token }` — `doc_keys` is exactly one entry: the primary membership's recovery-KEK wrap of the Home DEK. **The wrap is never released without this proof.** `recovery_session_token` is single-use and TTL 15 min — long enough to type a strong new password without rushing, short enough that an abandoned tab doesn't leave the reset window open.
4. Client unwraps the Home DEK locally with `recovery_kek`.
5. Client picks new password, derives new `master_salt`, `master`, `kek`, `auth_secret`; re-wraps the Home DEK.
6. POST `/api/account/password/reset { recovery_session_token, new_master_salt, new_auth_secret, new_doc_keys, device_name, device_kind }` → in one transaction validates + consumes the session token, updates password material, rewrites the primary membership's wrap, creates the device row; returns `{ device_id, device_token, primary_doc_id }`. `new_doc_keys` must name exactly the primary doc (400 otherwise; the session survives for a retry). Other memberships are untouched.
7. GET `/api/docs` with the new device token; unwrap every non-primary membership with the Home DEK.
8. WS connect, then `Pull` with what each doc holds (an empty vector on a fresh device).

## Account deletion (built 2026-11-03)

`DELETE /api/account { current_auth_secret }`, authed by the device token. The token says which account; the password says the person at the keyboard may erase it, the same re-auth boundary as `/password/change` (a left-open browser or an unlocked laptop must not be enough). A wrong password is the login's 401 `invalid_credentials` and nothing changes. There is no other path: someone who has lost the password recovers and resets first, then deletes.

**No email confirmation.** The address is an unverified identifier and self-hosters run without SMTP (§Account model), so a confirmation mail proves nothing and could land with a stranger. A logged-in device already holds the DEK and could sync away every item anyway; the password gate is the only check that adds something.

**Immediate and final.** No soft-delete or grace period: the server holds only ciphertext it cannot read, the password gate covers the fat-finger case, and for a single-user self-hosted tool "delete" should mean delete. A hosted deployment that wants a cooling-off window layers it on top the way email verification is planned, without changing this flow.

**What goes, in one transaction** (`auth::queries::delete_account`):
- Every doc the account **owns** — Home and every doc it created — is purged for everyone, exactly as `DELETE /api/docs/:id` does it (`sharing-plan.md` §Deletion): updates, rollups, `doc_peers`, invites, memberships, then the `docs` row (after the account row, which references Home). Unilateral by necessity: ownership transfer is not built, so every doc has exactly one owner and a doc never outlives its last owner. Other members keep what they already synced.
- Memberships in other people's docs are deleted outright, not tombstoned: `removed_at` exists so a later invite can reactivate the row, and there is no account left to reactivate. Those docs are untouched.
- Devices, recovery sessions, and invites the account issued. Invites it *consumed* keep `consumed_at` and lose the dangling `consumed_by_account_id`.
- The `accounts` row last, which frees the email for a fresh signup. `created_by` attribution inside other people's docs is an opaque id in ciphertext and stays.

Then the route tells live sessions: `close_doc` on every purged doc (every other member and the account's other devices get `DocClosed { reason: "account deleted" }`; the deleting device gets a silent unbind and tears its docs down itself on the reply) and `close_for_account` on every doc the account merely belonged to. The reply carries the clear-cookie `Set-Cookie`. The account's other devices fail their next authed call with 401; the web runtime's auth-failure path only forgets keys (`pwa-plan.md`), so their local unsynced work is not destroyed, merely unreadable.

**Clients.** The web dialog (Settings → Account → Danger zone → Delete account) says what goes, lists every open workspace with an Export JSON button (offered, never forced: the export is the semantic dump, not a history backup), and gates confirm on the typed email plus the password; on success it runs the sign-out wipe without the server call (`logout({ wipeLocal, serverGone })`) and drops to a fresh anonymous session. The CLI is `monoplan auth delete-account` (`cli.md`): the same warning and export hint, the email typed back, the password prompted, then the `logout` purge. The macOS app (built 2026-11-15) is Settings → Account → Delete Account…: a sheet with the CLI's warning and the password (no typed-back email, unlike the CLI and web), calling `monoplan-ffi::delete_account` (the CLI's `delete_account`, shared) after stopping its engine; on success the profile is wiped as after Sign Out and the next engine seeds a fresh local workspace. No export button: the app has no export yet. The iOS app (built 2026-11-15) is the same flow: Settings → Delete Account… (shown only when signed in to an account) opens a sheet with the warning and the password, calls `monoplan-ffi::delete_account` after stopping its engine, and on success wipes the profile and clears the widget snapshot as after Sign Out. No emailed confirmation on any client: the password is the re-auth boundary, and the server sends no mail.

**Not built:** an operator-side delete in the admin API for someone who has lost every credential and asks by email; "delete the account but keep my data on this device" (signup adoption in reverse: Home stays as the local anonymous doc under its DEK, which is possible, unlike after sign-out).

## Rate limiting

All three credential endpoints (`/prelogin`, `/login`, `/recover`) rate-limit per-IP and per-email with exponential backoff. `DELETE /api/account` verifies a password too and shares `/login`'s limits. `/recover` gets the strictest limits — it gates the recovery wrap, so a successful brute-force is account takeover, not just a login. `/prelogin` is the most lenient (legitimate clients hit it on every login).
