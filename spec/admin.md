# Admin API

The admin API exposes coarse server metadata only, and sets one thing: an
account's storage limit. It must never expose encrypted
payloads, credentials, password material, recovery material, or decrypted user
content.

## Authentication and availability

- `admin_password_hash` is an optional server configuration value containing an
  Argon2id PHC string.
- When it is absent, admin routes are not mounted and therefore return `404`.
- When it is present, callers authenticate with
  `Authorization: Bearer <admin-password>` over TLS.
- Missing or invalid credentials return JSON with `401 Unauthorized`.
- The plaintext admin password must never be stored or logged.

Generate a hash by piping one password line to:

```sh
monoplan-server hash-admin-password
```

## `GET /admin/stats`

Returns JSON:

```json
{
  "accounts": 1,
  "devices": 3
}
```

`accounts` and `devices` are counts of the current rows in their respective
tables. Device revocation deletes the device row, so `devices` excludes revoked
devices.

## `GET /admin/accounts/:email/storage`

What the account's attachments use and its limit (`attachments.md` "Quota"):

```json
{ "used_bytes": 5120, "limit_bytes": 1073741824 }
```

`404` when there is no such account. The email is matched as signup stores it
(trimmed, lowercase).

## `PUT /admin/accounts/:email/storage`

`{ "limit_bytes": 1073741824 }` gives the account a limit of its own; `null`
puts it back on the server's `max_account_file_bytes`. The field is required.
Answers as the `GET`. Lowering a limit deletes nothing.

e.g. curl -v -H 'Authorization: Bearer <pw>' https://alpha.monoplan.app/admin/stats
