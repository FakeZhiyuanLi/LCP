# LCP Sync v1: encrypted backup and restore on a self-hosted server

This is the v1 design for LCP Sync. The server lives in [`sync/`](../sync/README.md).

## Decisions

- **Backup and restore, not live sync.** Each library uploads its transcripts and class information automatically. Any Mac can restore them into a **fresh** library. Live two-way sync between Macs is deferred to v2.
- **Encrypted on the Mac.** The server stores only ciphertext plus the minimum metadata it needs (sizes, IDs, order). The operator, the server's backups and anyone who compromises the server cannot read transcripts or class information.
- **Multi-student accounts, invite-only.** The invite command refuses to run until a privacy-notice URL is configured. The one exception is a single **bootstrap invite** for the operator's own first account, allowed only while no account exists, so a new deployment runs with only the operator's account at first.
- **Desktop is the only client.** No web view.
- **Hosting:** `https://<your-domain>/api/sync/v1/` behind an existing nginx with TLS, using that one path prefix everywhere.

## What is backed up

An explicit, versioned **sync projection** with an allow-listed DTO per kind. It never encodes the app's domain structs directly. A test encodes a fixture full of sentinel paths and IDs and asserts that none of them appear.

| Kind | Fields |
| --- | --- |
| Term | id, name, startDate, endDate, timeZoneID, archived |
| Course | id, code, title |
| Class | id, termID, courseID, courseCode, title, section, instructor, archived, sessionDetails, location |
| Recording | id, classID (current association only), acceptedJobID, filename, sizeBytes, sha256, capturedAt, timeZoneID, retired, currentTranscriptRevisionID |
| Transcript revision | id, recordingID, acceptedJobID, createdAt, duration, payload digest and byte count; the cues and events come from the payload |
| Transcript payload | the exact payload bytes (at most 32 MiB each) |
| Pinned payloads | the library's explicit `pinnedPayloads` digests |

`sessionDetails` and `location` stay in the Class DTO as free text the student typed.

Never backed up: local audio and `localAudioPath`, source materials, chat history, activities, coursework, agent grants, connections and proposals, Canvas and Drive IDs, recording destinations, Keychain items, association history, retained citations, and the demo profile. Transcript revisions the student purged are recorded in the ledger and not re-added.

## Encryption and keys

- **Account data key:** 32 random bytes, generated on the Mac at sign-up. It is never displayed. Payloads and manifests are sealed with ChaCha20-Poly1305 (CryptoKit) with a fresh random nonce, as `ChaChaPoly.SealedBox.combined` (nonce, ciphertext, tag). `blob_id` is the SHA-256 of that combined box. The associated data binds `user_id`, `library_id`, `blob_id` and the data-key version.
- **Password-derived keys:** the Mac derives a master key from the password with Argon2id (64 MiB, 3 iterations, per-account random salt). A stolen server database then needs an Argon2id guess per password to open a wrapped key. The app vendors the CC0-licensed reference Argon2 C implementation into the desktop package, so nothing is downloaded at build time. HKDF-SHA256 splits the master key into an **auth key** (info `lcp-sync-auth-v1`, 32 bytes), sent to the server, and a **key-encryption key** (info `lcp-sync-kek-v1`, 32 bytes), which never leaves the Mac. The raw password is never sent. Passwords have at least 12 characters and pass a common-password check.
- **Wrapped data key:** the server stores the data key sealed with the key-encryption key, so signing in on a new Mac needs only the password. Each wrap is sealed with associated data `user_id` plus a wrap version and stored as `nonce || ciphertext || tag`.
- **Recovery secret:** a separate random secret, with a checksum, shown once at sign-up in fixed-length groups. The UI requires the student to confirm they saved it. It wraps the data key a second time, and the server stores that **recovery wrap**. With it, a student can recover after an operator password reset.
- **Probe check:** before sign-up or a password change completes, the Mac unwraps what it is about to upload and decrypts a probe blob.
- **Password change:** the Mac re-wraps the data key with the new key-encryption key. It needs the current password.
- **Operator reset:** restores the login only. The UI says plainly that the data needs the recovery secret.
- **Recovery after a reset:** the Mac completes the reset without a new password wrap (`new_wrapped_key` omitted). The server keeps the stored wrap, consumes the code, revokes every token, issues one, and returns `user_id`, the stored wrapped key and the recovery wrap. The Mac unwraps the data key with the recovery secret, runs the probe check, and installs the new password wrap with `POST /account/password` (current auth key = the new one). A Mac that still holds the data key may instead send `new_wrapped_key` directly.

## Accounts and authentication

- `POST /auth/prelogin {username}` returns the salt. For an unknown username it returns `HMAC-SHA256(server_secret, username)` truncated to the real salt length, so it does not reveal which usernames exist. Prelogin does the same work for known and unknown usernames.
  - **Accepted limitation:** a real salt changes on every password change or reset, while a fake salt never changes. Someone who polls prelogin for a username over time can therefore learn that it is a real account once its salt changes. Usernames are not secret in an invite-only service, and the salt reveals nothing else, so v1 accepts this.
- `POST /auth/register` takes an invite code, the username, auth key, salt, wrapped key and recovery wrap, and returns a device token. "Username taken" is reported only after a valid invite; this oracle is accepted because invites are required.
- `POST /auth/login {username, auth_key, device_name}` returns a device token and the wrapped keys.
- The server hashes the auth key with Argon2id (64 MiB, 3 iterations). At most **2 concurrent hashes** run, behind a semaphore; an overflow returns 429 with `Retry-After`. Unknown usernames get a dummy hash, so timing reveals nothing. Backoff and IP limits apply before hashing.
- **Device tokens:** `lcps_` plus 32 random bytes. The server stores only the SHA-256. Idle expiry is 90 days, with `last_used` updated at most once a day; the absolute lifetime is one year. Logout deletes the calling token's row.
- **Sensitive actions require the current auth key:** change password, revoke a device, delete a library's backups, expire generations, delete the account. Because a stolen token would otherwise be an unthrottled password oracle, these share a backoff per user (the same 60-second-capped schedule, applied before hashing). A failure returns 403, success clears the counter, and 10 consecutive failures also revoke the calling token. A password change issues a fresh token and revokes every earlier one. Account deletion also requires the username and is held for 7 days, during which the operator can cancel it; then the account is hard-deleted.
- **Account endpoints** each run in one SQLite transaction:
  - Password change: `{current_auth_key, new_salt, new_auth_key, new_wrapped_key}`. Revokes every token and issues a new one.
  - Operator reset completion: `{reset_code, new_salt, new_auth_key, new_wrapped_key}`. The server cannot check that the new wrap holds the same data key and does not try; the recovery wrap is unchanged.
  - `wrapped_key` and `salt` lengths are capped. There is no token-only write of a wrapped key. Wrapped keys are returned only by login, reset and password change, never by `GET /account`.
- **Invite and reset codes:** 128-bit random (`secrets.token_urlsafe(16)`), stored only as SHA-256, consumed atomically (`UPDATE … WHERE used_at IS NULL AND expires_at > now RETURNING`). Invites expire in 7 days and resets in 24 hours. The CLI prints a code once; codes are never logged. The operator records the identity check made before issuing a reset. An account has at most one open reset code: creating one voids older ones, and a completed reset or a password change voids every open code in the same transaction.
- **Brute force:** login backoff per `(account, client IP or IPv6 /64)` and per account alone, whatever the address, each capped at 60 seconds with no outright lockout, so rotating prefixes inside a /48 or /56 does not speed up guessing at one account. Requests that bear a valid token are never delayed by login backoff. Every request that hashes (login, register, reset) also spends from budgets that ignore the username, per client IP or IPv6 /64 (30 per minute) and per IPv6 /48 (60 per minute), checked before hashing.
- **Returning devices are not locked out:** every successful register, login or reset returns a **login marker**, a random secret stored only as SHA-256 (up to 20 per account, valid 180 days). The Mac keeps it in the Keychain and sends it with later logins. The marker grants no access; it only lets that device skip the per-account backoff and use the second Argon2id slot, which is reserved for such logins and for token holders confirming sensitive actions. Anonymous requests share the other slot, so an attack on a username cannot keep its student from signing in. nginx applies `limit_req` on `/api/sync/v1/auth/` only, keyed by IPv4 address or IPv6 /64, so first backups are not throttled.

## Protocol

Everything is scoped to the token's user through one data-access layer that takes the user from the verified token. Primary and foreign keys include `user_id`.

- **Libraries:** each local library gets a random library ID, stored in the Mac's sync ledger. Backups are namespaced by `(user_id, library_id)`. `GET /libraries` lists them for restore.
- **Blobs:** `PUT /libraries/{lib}/blobs/{blob_id}` stores one encrypted blob. The server verifies that `blob_id` is the SHA-256 of the received bytes and checks the size. `HEAD` and `GET` require a token and check only the user's own table row. `POST /libraries/{lib}/blobs/missing {ids[≤1000]}` returns which blobs are not stored, so a first backup needs one round trip instead of one per blob.
  - **Storage:** `blobs/{user_id}/{lib}/{aa}/{blob_id}`, with `blob_id` matched against `^[0-9a-f]{64}$` before any path is built. Uploads stream to a temp file while hashing; the size limit is enforced from `Content-Length` before the body is read, and again while reading. The server fsyncs the file, renames it, fsyncs the directory, and only then inserts the row and charges the quota, together in one transaction. An upload holds a shared lock from before its file appears until its row commits, and gc's file sweep takes that lock exclusively, so the sweep never removes a file whose row is about to be committed. A crash before that commit leaves only a file without a row, which gc removes; concurrent uploads near the quota can briefly overshoot on disk by their own sizes before the losers delete their files. There is no cross-user deduplication. If a file ever goes missing under its row, `missing` reports the blob and a re-upload repairs it.
- **Generations:** `POST /libraries/{lib}/generations {manifest_blob_id, referenced_blob_ids, base_seq}` records one complete backup. A 400 `missing_blobs` error lists the caller's own missing IDs. The manifest is an encrypted blob listing every projected record and the blob that holds each payload. `referenced_blob_ids` must equal the manifest blob plus every payload blob the manifest names; the client is tested for this. In one SQLite transaction (`BEGIN IMMEDIATE`) the server rejects a generation whose `manifest_blob_id` is not in that set or that references a blob it does not have, assigns `seq` from a counter bumped inside the transaction, and returns it. A stale `base_seq` for the library returns 409, so two Macs cannot silently overwrite each other's lineage for one library.
- **Restore:** `GET /libraries/{lib}/generations?limit=…` lists generations. The client downloads the chosen manifest and its blobs, decrypts them and verifies every payload digest. Restore uses the existing restore path: it builds a `ContextState` with `associationHistory` nil (validate allows it) and never calls `update()`. It writes each payload with media type `application/vnd.lcp.transcript+json`, then follows the existing staging, `validate` (payloads required), `writeState` and `commitRestore` shape, into a new folder as `recoverToNewProfile` does. Cues, audio events, duration and `usesRecordingTiming` are rebuilt from the payload JSON. A revision whose blob is missing or corrupt is dropped from the state, `currentTranscriptRevisionID` is cleared where it pointed at it, and the UI lists those transcripts as unavailable; this does not block the rest.
- **Restored transcripts are pinned:** on install, each restored revision's content digest is added to `pinnedPayloads`, so Clear Unpinned Cache cannot delete them.
- **Library size limit:** before installing a restore, the Mac estimates `encode(state).count`. If it would exceed 64 MiB, it offers to install current revisions only, or stops with that error instead of a partial write.
- **Retention and deletion:** the server never expires generations on its own; the per-account quota bounds retention, and a stolen token cannot age out real backups. The student expires generations with `POST /libraries/{lib}/generations/expire {auth_key, seqs | before_seq, include_latest}`, which deletes them in one transaction. Unless `include_latest` is true it refuses both the latest sequence number and the newest generation that still exists, so it never removes a library's last backup by accident; sequence numbers are never reused. Deleting a library's backups also requires the auth key. Blobs referenced by no generation are garbage-collected after a 24-hour grace period. The privacy notice says that deleted transcripts remain in a library's backups until those generations are expired or the library's backup is deleted.
- **Server restore safety:** the server keeps a `server_epoch`, regenerated by the restore runbook, and each account has its own epoch, regenerated when that one account is imported. Epochs sort by creation time, and the server returns the newer of the two. Clients compare it and, on a mismatch, re-upload a complete generation, so restoring one student does not make every Mac re-upload.

## Desktop

- **Sync ledger** `sync.sqlite` in the library root, outside `ContextState`. It holds the server URL, account, library ID, last uploaded `seq`, the map from payload digest to blob ID, and the purged-revision set. Server state never enters `ContextState` or portable backups.
- **Upload trigger:** when the repository revision changes and on a timer, the Mac diffs the projection against the ledger, uploads the missing blobs, then posts one generation. It works for changes from the app, the agent bridge and the feed.
- **Keychain:** the token and data key go in per-library items, `org.lcp.Desktop.sync.<digest of root>`, `WhenUnlockedThisDeviceOnly`, not synchronizable. A library is bound to `(server URL, user ID, library ID)` and refuses to back up to a different account. The demo profile never syncs.
- **Settings > Sync:** server URL (empty by default, https only), sign up with an invite code, sign in, recovery-secret display and confirmation, last backup time, restore into a new library, devices, sign out, change password, delete account.

## Server operations

- Python package `sync/lcp_sync` (FastAPI, uvicorn with one worker, SQLite in WAL mode with `busy_timeout=5000` and `foreign_keys=ON`, argon2-cffi), with dependencies pinned with hashes. Configuration lives outside the checkout.
- Runs as a dedicated `lcpsync` user under a hardened systemd unit: `ProtectSystem=strict`, `ReadWritePaths` set to the data directory, `NoNewPrivileges`, `PrivateTmp`, `PrivateNetwork`, `ProtectHome`, `MemoryMax`. It listens only on a Unix socket, created by a systemd socket unit with mode 0660 and a group chosen by the operator, so only processes in that group (and the service) can reach it; there is no TCP port for another site's app, or an SSRF in one, to call. Any process in the socket's group can connect and choose the client address the app sees, so the operator should use a dedicated group that only the nginx worker user is in, and run no other service as that user. Loopback TCP exists only for tests. The one-time sudo steps (user, units, nginx files) ship as one reviewed script for the operator to run. It accepts a new data directory outside system locations (`/etc`, `/usr`, `/home`, `/root`, `/run`, `/tmp`, `/var/tmp`, `/proc`, `/sys`, `/dev`, `/boot` and its own install, config and socket directories, checked before and after resolving symlinks) or an existing directory that `lcpsync` already owns, and it re-checks ownership and refuses symlinks immediately before every `chown -h` or `chmod`. It tests the nginx files with `nginx -t` inside a throwaway server block before installing them.
- **nginx:** overwrite `X-Forwarded-For` with `$remote_addr`. The app trusts that header only on the Unix socket and ignores it on TCP. `client_max_body_size 33m` on blobs only and 1 MiB elsewhere. Neither nginx nor the app logs `Authorization` or blob IDs; logs keep route templates only. No CORS headers.
- **Disk guard:** uploads are refused with 507 when free space is below 15%. Quotas are charged atomically (`UPDATE users SET bytes = bytes + ? WHERE id = ? AND bytes + ? <= quota`), in the same transaction as the blob row. Every gc run also resets each account's usage to the sum of its stored blobs. The default quota is 250 MiB per student.
- **Event loop:** SQLite calls in the streaming upload run in the thread pool. A lock wait longer than `busy_timeout` returns 503 with `Retry-After`. gc deletes files only after its transaction commits.
- **Backups:** nightly SQLite `.backup` first, then an incremental copy of the blob tree, pulled to another host with `rsync --link-dest` by a dedicated account in the service group that can read only `snapshots/`. The data is already ciphertext. Blob GC, purge, export, import and library-file removal all run under one maintenance lock, so they pause during the backup; a library's files are removed by the next gc, not by the request. A restore drill is part of acceptance.
- **Monitoring:** `/api/sync/v1/health` returns only `{"ok": true}` or `{"ok": false}`.
- **Per-user export and import** in the CLI, so one student can be restored without rolling back everyone.

## Implementation phases

Each phase ends with tests, a diff review and an independent validation pass.

1. **Server:** accounts, prelogin, invites with the privacy-notice gate, tokens, blobs, generations, orphan GC, quotas, the disk guard, CLI, a hardened unit and a sudo script. A pytest suite with fictional data, including a two-user isolation test on every endpoint. Runs on Linux with Python 3.12 or newer.
2. **Desktop:** key derivation and wrapping, the projection DTOs with sentinel tests, the sync ledger, upload, restore into a new library, and Settings > Sync, tested against an in-process stub server.
3. **Deployment:** the operator runs the sudo script once, then deploys the service and the backup pull, and records the endpoint in their monitoring.
4. **End-to-end check** with a fictional library: sign up, back up, restore into a fresh library on a second profile with byte-identical payloads, change the password, use the recovery secret after a reset, revoke a device, and delete the account.

## Server API notes (phase 1)

These record how the server realizes the design where the design left details open.

- All bodies are JSON; binary values (keys, salts, wraps) are standard base64. Errors are `{"error": "<code>"}`; invalid input returns 400 without echoing values.
- **Register** takes `{invite_code, user_id, username, auth_key, salt, wrapped_key, recovery_wrapped_key, device_name}`. A bootstrap invite registers only while no account exists, and that registration voids every other open bootstrap invite; a regular invite needs the privacy-notice URL. Register, login and reset responses include `login_marker`, and login accepts an optional `login_marker`. The client generates `user_id` (32 lowercase hex characters, 128 random bits), because the wrap and blob associated data bind `user_id` before the account exists. The salt is exactly 16 bytes, the auth key exactly 32 bytes, and each wrap 28 to 256 bytes. Usernames match `^[a-z0-9][a-z0-9._-]{2,31}$`. A taken username or user ID returns 409 without consuming the invite.
- **Login and reset** return `wrapped_key` and `recovery_wrapped_key`; password change returns both as well. Reset completion takes `{reset_code, new_salt, new_auth_key, new_wrapped_key?}`, revokes every token and refuses an account that is pending deletion. The CLI never prints a wrap.
- **Other endpoints:** `POST /auth/logout`, `GET /account` (usage and quota, never wraps), `POST /account/password`, `POST /account/delete {auth_key, username}` (202 with `delete_due_at`; it revokes every token and refuses logins until the operator cancels or the account is purged), `GET /devices`, `POST /devices/{device_id}/revoke {auth_key}`, `GET /libraries`, `POST /libraries/{lib}/delete {auth_key}`, `GET|HEAD|PUT /libraries/{lib}/blobs/{blob_id}`, `POST /libraries/{lib}/blobs/missing`, `POST|GET /libraries/{lib}/generations` (`limit` 1–500, optional `before_seq`, newest first), `POST /libraries/{lib}/generations/expire` (200 with `expired` seqs; 409 `latest_generation` with `latest_seq`), `GET /health`.
- **Library IDs** are 32 lowercase hex characters. A library exists once its first blob is stored. `base_seq` is 0 for the first generation; a 409 carries `latest_seq`.
- **Status codes:** 401 for a missing or expired token, 403 for a wrong auth key or code, 404 for anything not owned by the caller, 411 without `Content-Length`, 413 over the blob size limit, 429 with `Retry-After` for backoff, the hashing budget or a full hashing semaphore, 503 with `Retry-After` when the database is busy, 507 with `quota_exceeded` or `server_storage_low`.
- **server_epoch** (the newer of the server and account epochs) is returned by register, login, reset, `GET /libraries`, and the generation post and list endpoints.
- **Orphan grace:** the 24-hour period runs from a blob's last upload or `missing` check, so a blob the client just confirmed is present is not collected before its generation is posted.

## Deferred to v2

Live two-way sync between Macs, association history and retained citations, a web view, open sign-up, and device-name and last-use display beyond a simple list.
