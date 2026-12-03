# LCP Sync v1: encrypted backup and restore on a self-hosted server

This is the v1 design for LCP Sync. The server lives in [`sync/`](../sync/README.md).

## Decisions

- **Backup and restore, not live sync.** Each library uploads its transcripts and class information automatically. Any Mac can restore them into a **fresh** library. Live two-way sync between Macs is deferred to v2.
- **Encrypted on the Mac.** The server stores only ciphertext plus the minimum metadata it needs (sizes, IDs, order). The operator, the server's backups and anyone who compromises the server cannot read transcripts or class information. The one exception is a class the student explicitly shares with an agent, which the server can read ([Agent access](#agent-access)).
- **Multi-student accounts, invite-only.** The invite command refuses to run until a privacy-notice URL is configured. The one exception is a single **bootstrap invite** for the operator's own first account, allowed only while no account exists, so a new deployment runs with only the operator's account at first.
- **Desktop is the only client.** No web view.
- **Hosting:** `https://<your-domain>/api/sync/v1/` behind an existing nginx with TLS, using that one path prefix everywhere.

## What is backed up

An explicit, versioned **sync projection** with an allow-listed DTO per kind. It never encodes the app's domain structs directly. A test encodes a fixture full of sentinel paths and IDs and asserts that none of them appear.

| Kind | Fields |
| --- | --- |
| Term | id, name, startDate, endDate, timeZoneID, archived |
| Course | id, code, title |
| Class | id, termID, courseID, courseCode, title, section, instructor, archived, credits, sessionDetails, location, color (optional, build 122: only when the student chose one), sidebarPosition (optional, build 123: only in a term the student reordered) |
| Recording | id, classID (current association only), acceptedJobID, filename, sizeBytes, sha256, capturedAt, timeZoneID, legacyLocalTimestamp (the time read from an older recording's filename), retired, currentTranscriptRevisionID |
| Transcript revision | id, recordingID, acceptedJobID, createdAt, duration, payload digest and byte count; the cues and events come from the payload |
| Transcript payload | the exact payload bytes (at most 32 MiB each) |
| Pinned payloads | the library's explicit `pinnedPayloads` digests |

`sessionDetails` and `location` stay in the Class DTO as free text the student typed.

Never backed up: local audio and `localAudioPath`, source materials, chat history, activities, coursework, agent grants, connections and proposals, Canvas and Drive IDs and the Canvas import setting, recording destinations and Drive folder requests, a recording's status facts (server receipt, processing, quality, Drive publication, external ingestion; a restore sets only whether a transcript is available), feed generations, Keychain items, association history, retained citations, and the demo profile. Transcript revisions the student purged are recorded in the ledger and not re-added.

## Encryption and keys

- **Account data key:** 32 random bytes, generated on the Mac at sign-up. It is never displayed. Payloads and manifests are sealed with ChaCha20-Poly1305 (CryptoKit) with a fresh random nonce, as `ChaChaPoly.SealedBox.combined` (nonce, ciphertext, tag). `blob_id` is the SHA-256 of that combined box, so it cannot itself be inside the associated data. The associated data is `lcp-sync-blob`, `v1`, `user_id`, `library_id`, `k<data-key version>` and the blob's role (`manifest`, or `payload:<plaintext SHA-256>` so a payload opens only in the slot its manifest names), joined with NUL bytes. Before decrypting, the Mac checks that the downloaded box hashes to the `blob_id` it asked for.
- **Password-derived keys:** the Mac derives a master key from the password, in Unicode NFC, with Argon2id version 0x13 (64 MiB, 3 iterations, parallelism 1, 32-byte output, per-account random 16-byte salt). A stolen server database then needs an Argon2id guess per password to open a wrapped key. The app vendors the CC0-licensed reference Argon2 C implementation into the desktop package, so nothing is downloaded at build time. HKDF-SHA256 with an empty salt splits the master key into an **auth key** (info `lcp-sync-auth-v1`, 32 bytes), sent to the server, and a **key-encryption key** (info `lcp-sync-kek-v1`, 32 bytes), which never leaves the Mac. The raw password is never sent. Passwords have at least 12 characters and pass a common-password check.
- **Wrapped data key:** the server stores the data key sealed with the key-encryption key, so signing in on a new Mac needs only the password. Each wrap is sealed with associated data `lcp-sync-wrap`, the wrap version `v1`, the wrap kind (`password` or `recovery`) and `user_id`, joined with NUL bytes, and stored as `nonce || ciphertext || tag` (60 bytes).
- **Recovery secret:** 128 random bits plus a 32-bit checksum (the first 4 bytes of SHA-256 of `lcp-sync-recovery-checksum-v1` followed by the secret), shown once at sign-up as 8 groups of 4 Crockford base32 characters; a typo fails the checksum. Its wrapping key is HKDF-SHA256 of the secret with an empty salt and info `lcp-sync-recovery-v1`. The account is registered only after the student confirms they saved the secret, so the server never holds a wrap for a secret nobody kept. It wraps the data key a second time, and the server stores that **recovery wrap**. With it, a student can recover after an operator password reset.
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
- **Generations:** `POST /libraries/{lib}/generations {manifest_blob_id, referenced_blob_ids, base_seq}` records one complete backup. A 400 `missing_blobs` error lists the caller's own missing IDs. The manifest is an encrypted blob listing every projected record and the blob that holds each payload. `referenced_blob_ids` must equal the manifest blob plus every payload blob the manifest names; the client is tested for this. In one SQLite transaction (`BEGIN IMMEDIATE`) the server rejects a generation whose `manifest_blob_id` is not in that set or that references a blob it does not have, assigns `seq` from a counter bumped inside the transaction, and returns it. A stale `base_seq` for the library returns 409, so two Macs cannot silently overwrite each other's lineage for one library. The Mac retries only when the newest generation is its own earlier post whose reply was lost, or when the server was restored to an older state; otherwise automatic backup stops and Settings offers **Back Up Anyway**, a deliberate override.
- **Restore:** `GET /libraries/{lib}/generations?limit=…` lists generations. The client downloads the chosen manifest and its blobs, decrypts them and verifies every payload digest. Restore uses the existing restore path: it builds a `ContextState` with `associationHistory` nil (validate allows it) and never calls `update()`. It writes each payload with media type `application/vnd.lcp.transcript+json`, then follows the existing staging, `validate` (payloads required), `writeState` and `commitRestore` shape, into a new folder as `recoverToNewProfile` does. Cues, audio events and `usesRecordingTiming` are rebuilt from the payload JSON (a payload without `uses_recording_timing`, as the feed writes, restores as nil, as it was saved); duration comes from the revision record. A revision whose blob is missing or corrupt, or that the library's own transcript rules reject, is dropped from the state, `currentTranscriptRevisionID` is cleared where it pointed at it, and the UI lists those transcripts as unavailable; this does not block the rest.
- **Restored transcripts are pinned:** on install, each restored revision's content digest is added to `pinnedPayloads`, so Clear Unpinned Cache cannot delete them.
- **Library size limit:** before installing a restore, the Mac estimates `encode(state).count`. If it would exceed 64 MiB, it offers to install current revisions only, or stops with that error instead of a partial write.
- **Retention and deletion:** the server never expires generations on its own; the per-account quota bounds retention, and a stolen token cannot age out real backups. The student expires generations with `POST /libraries/{lib}/generations/expire {auth_key, seqs | before_seq, include_latest}`, which deletes them in one transaction. Unless `include_latest` is true it refuses both the latest sequence number and the newest generation that still exists, so it never removes a library's last backup by accident; sequence numbers are never reused. Deleting a library's backups also requires the auth key. Blobs referenced by no generation are garbage-collected after a 24-hour grace period. The privacy notice says that deleted transcripts remain in a library's backups until those generations are expired or the library's backup is deleted.
- **Server restore safety:** the server keeps a `server_epoch`, regenerated by the restore runbook, and each account has its own epoch, regenerated when that one account is imported. Epochs sort by creation time, and the server returns the newer of the two. Clients compare it and, on a mismatch, re-upload a complete generation, so restoring one student does not make every Mac re-upload.

## Desktop

- **Sync ledger** `sync.sqlite` in the library root, outside `ContextState`. It holds the server URL, account, library ID, last uploaded `seq`, the map from payload digest to blob ID, and the purged-revision set. Server state never enters `ContextState` or portable backups.
- **Upload trigger:** when the repository revision changes and on a timer, the Mac diffs the projection against the ledger, uploads the missing blobs, then posts one generation. It works for changes from the app, the agent bridge and the feed.
- **Keychain:** the device token, data key and login marker go in per-library generic-password items, `org.lcp.Desktop.sync.<digest of root>`, not synchronizable, in the login (file-based) keychain like the app's other credentials. The items request `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, but the file-based keychain does not enforce accessibility classes: the items are protected by the login keychain's lock and the item's access list (other apps must ask). The data-protection keychain would enforce the class but needs an application-identifier entitlement that the ad-hoc-signed app does not have. A 401 forgets only the device token; the data key stays until sign-out or account deletion. A library restored from LCP Sync is bound to the same account under its own library ID and signs in on its own; no token or key is copied. A library is bound to `(server URL, user ID, library ID)` and refuses to back up to a different account. The demo profile never syncs.
- **Settings > Sync:** server URL (empty by default, https only), sign up with an invite code, sign in, recovery-secret display and confirmation, last backup time, restore into a new library, devices, sign out, change password, delete account.

## Server operations

- Python package `sync/lcp_sync` (FastAPI, uvicorn with one worker, SQLite in WAL mode with `busy_timeout=5000` and `foreign_keys=ON`, argon2-cffi), with dependencies pinned with hashes. Configuration lives outside the checkout.
- Runs as a dedicated `lcpsync` user under a hardened systemd unit: `ProtectSystem=strict`, `ReadWritePaths` set to the data directory, `NoNewPrivileges`, `PrivateTmp`, `PrivateNetwork`, `ProtectHome`, `MemoryMax`. It listens only on a Unix socket, created by a systemd socket unit with mode 0660 and a group chosen by the operator, so only processes in that group (and the service) can reach it; there is no TCP port for another site's app, or an SSRF in one, to call. Any process in the socket's group can connect and choose the client address the app sees, so the operator should use a dedicated group that only the nginx worker user is in, and run no other service as that user. Loopback TCP exists only for tests. The one-time sudo steps (user, units, nginx files) ship as one reviewed script for the operator to run. It accepts a new data directory outside system locations (`/etc`, `/usr`, `/home`, `/root`, `/run`, `/tmp`, `/var/tmp`, `/proc`, `/sys`, `/dev`, `/boot` and its own install, config and socket directories, checked before and after resolving symlinks) or an existing directory that `lcpsync` already owns, and it re-checks ownership and refuses symlinks immediately before every `chown -h` or `chmod`. It tests the nginx files with `nginx -t` inside a throwaway server block before installing them.
- **nginx:** overwrite `X-Forwarded-For` with `$remote_addr`. The app trusts that header only on the Unix socket and ignores it on TCP. `client_max_body_size 33m` on blobs and agent share payloads only and 1 MiB elsewhere. Neither nginx nor the app logs `Authorization` or blob IDs; logs keep route templates only. No CORS headers.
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

## Agent access

Persistent agents (Grok Bot first) read a student's shared class context through a remote MCP endpoint on the same server, with access the student grants per agent and can revoke. This section is the agent-access design as built in `sync/lcp_sync/agent_*.py`. Where an earlier review draft differs (for example, "the same projection code as backups" or an nginx limit per token), this section is authoritative.

### Decisions

- **Standard interface.** `POST /api/agent/v1/mcp`: plain JSON-RPC 2.0 with JSON responses (MCP Streamable HTTP without server-initiated streams). Each request carries `Authorization: Bearer lcpa_…`. The transport is stateless: there is no session ID, `GET` returns 405, and every message, including `initialize` and `tools/list`, is authenticated. `initialize` is therefore not required before other methods.
- **Backups stay end-to-end encrypted.** Agent access uses a separate, explicit **agent share**: for each grant, the Mac uploads a server-readable snapshot of only the classes the student chose. The server can read shared classes by design. Unshared classes are never readable by the server.
- **Who can read a share.** The pre-share screen and the privacy notice name everyone who can read a shared class: the operator, other services on the same host, and the agent's provider, whose servers receive tool results. Settings > Agent access lists exactly what is shared: course code, class title, term, section, the instructor's name, each recording's **filename** (the desktop's recording name, shown as it appears in LCP), capture time, duration and whether it is retired, and the transcripts.
- **Same semantics as the local bridge.** Tool conventions, untrusted-evidence wording, resources and citation links follow `LCPAgentBridge`, so a citation an agent returns opens in LCP Desktop.

### Supported agents

| Agent | v1 |
| --- | --- |
| Grok Bot | Supported: remote MCP connector with a URL and bearer token |
| Hermes | Supported: bearer token |
| Claude Code | Supported: an HTTP MCP server with an `Authorization` header |
| ChatGPT / Dots, hosted Claude | Future work: they expect OAuth 2.1 with protected-resource metadata, the next step |

### Grants and tokens

- Grants live under `/api/agent/v1/grants` and use the student's **device token** (`lcps_`). Creating a grant (`POST`, with `auth_key`, `name`, `class_ids` of up to 64 class UUIDs, `capabilities: ["read_context"]` and an optional `start_date`), rotating its token (`POST /{grant}/rotate {auth_key}`) and rebinding its publisher (`POST /{grant}/publisher {auth_key}`) also require the **current auth key**. They share the per-user sensitive-action backoff and its 403/429 answers. Listing (`GET`), revoking (`POST /{grant}/revoke`) and recent use (`GET /{grant}/usage?limit=1–200`) need only the device token. A student has at most 20 active grants.
- **Listing** shows each grant's status (`active`, `expired`, `rotation_required` or `revoked`), classes, start date, token expiry, publisher device, the current share generation with the device that published it, and the last use.
- **Agent tokens** are `lcpa_` plus 32 random bytes, shown once. The server stores only the SHA-256. A token is bound to one user and one grant and has a **180-day absolute lifetime**. **Rotate** issues a new token for the same grant and share.
- **401 errors** are distinct: `token_expired`, `token_revoked` and `unauthorized` (anything else). `token_revoked` covers rotation, revocation, a password change, an operator reset, an account deletion request and a restored snapshot, and is remembered for 180 days. Each 401 also carries `WWW-Authenticate`:
  - `Bearer realm="lcp"` without credentials;
  - `Bearer realm="lcp", error="invalid_token"` for an unknown token;
  - `Bearer realm="lcp", error="invalid_token", error_description="token_expired"` (or `"token_revoked"`).

  `list_classes` returns `token_expires_at` and `share_seq`, so a routine can warn the student before day 180 and notice a stale share.
- **Password changes and operator resets** retire every agent token of the account in the same transaction. Grants and shares remain, with status `rotation_required`; the student rotates each grant (with the new auth key) and gives the agent its new token.
- **Separate authenticators.** `lcpa_` tokens get `401` on every `/api/sync/v1/` route and on the student routes under `/api/agent/v1/grants`. `lcps_` device tokens get `401` on `/api/agent/v1/mcp`. A device token never acts as an agent, and an agent token never reaches sync, account, blob or grant routes.
- **Revoke** retires the token, deletes the grant's share rows and links, deletes cue sets no other grant links, and refunds the quota, in one transaction. It then checkpoints the WAL. **Account deletion requests** do the same for every grant immediately, without the 7-day hold.

### Share publication

- **Publisher device.** A grant is bound to the device that created it. Only that device may upload payloads or publish generations; any other device, even with a valid device token of the same account, gets `403 not_publisher`. Rebinding to another device (for example a new Mac) needs the auth key. A stolen device token therefore cannot change what agents read. The desktop must alert the student when it gets an unexpected `409 stale_base_seq`, or when a grant's `published_by_device_id` or `publisher_device_id` is not its own.
- **Uploads** follow the feed v1 pattern: immutable payloads first, `PUT /api/agent/v1/grants/{grant}/payloads/{sha256}`, then one generation, `POST /api/agent/v1/grants/{grant}/generations`.
- **Payloads** are the desktop's exact transcript payload bytes (`application/vnd.lcp.transcript+json`, at most 32 MiB), so citation digests match the desktop.
  - The upload streams to a private temp file (directories 0700) while hashing, checks the digest and size, and parses the cues (each at most 16 KiB of text, at most 200,000 cues). One payload is parsed at a time across the process; another upload waits up to 30 seconds and then gets `503 busy` with `Retry-After`.
  - The server keeps only the digest (for citations), the cues and the timing flag. The upload file is deleted after the commit, so desktop-only fields such as audio events and the audio file's name and digest are never kept. A body that is not a transcript payload gets `invalid_payload`.
  - Cues are stored **once per (student, digest)** and linked to every grant that uploaded it. If the student already has that digest, the PUT links it to the grant without reading the body. When the last link goes, the cues go.
- **Agent DTO**, an allow-listed schema of its own (not the backup projection), with unknown fields refused:

| Kind | Fields |
| --- | --- |
| Class | id, courseCode, title, term, section, instructor |
| Recording | id, classID, filename, capturedAt (ISO 8601 with a time zone, or null), timeZoneID, duration (seconds or null), retired, transcript (revisionID, sha256, byteCount, acceptedJobID) or null |
| Generation | schema_version 1, base_seq, classes, recordings, payloads (the transcript digests) |

  There is no `sessionDetails`, `location` or other free text, no material or note, and only the current transcript revision of each recording.
- **Validation** runs in one `BEGIN IMMEDIATE` transaction, even for a valid device token:
  - Any class or recording outside the grant's class allow-list, a recording before the grant's `start_date` or without a capture time when a start date is set, or a listed payload that no allowed recording references gets `400 outside_grant`.
  - Payloads must be uploaded to this grant with the declared size (`missing_payloads`, `payload_size_mismatch`).
  - A stale `base_seq` gets `409 stale_base_seq`.
- **Atomic switch.** The same transaction:
  - replaces the grant's classes and recordings and records the publishing device and time;
  - unlinks the previous generation's payloads that the new one does not reference, and deletes cue sets that no grant links any more;
  - releases their charges and charges new digests.

  Any failure rolls everything back. Only the current generation is kept. A switch that removed cue text checkpoints the WAL.
- **Quota.** The account quota is charged with the payload size once per content digest per student, at generation commit, so a transcript shared with two agents is charged once. It is refunded when no current generation of that student references the digest. Separately, the stored cue text and its search index (estimated as twice the text plus 64 bytes per cue) count against `agent_index_quota_bytes` (64 MiB by default), checked at upload (`507 index_quota_exceeded`). gc reconciles account usage as blobs plus share charges and removes staged links that no generation references after 24 hours.
- **Withdrawn text.** The database runs with `PRAGMA secure_delete`, and on SQLite 3.42 or newer the FTS5 index uses its `secure-delete` option, set at init and at app start. Deleted cue rows and index entries are therefore overwritten in the database pages. After a revoke, an account deletion request, a generation switch that removed cue text, and every gc, the server runs `PRAGMA wal_checkpoint(TRUNCATE)`, so the withdrawn text also leaves the WAL. That is all that is guaranteed:
  - If another connection is reading at that moment, the truncation completes at a later checkpoint.
  - Copies outside the database, such as filesystem or disk snapshots or flash wear-levelling, are not covered.
  - Backup snapshots never contain share content (below).
- **Backup snapshots** are written to a private temp file (0600 in a 0700 directory). The copy is scrubbed of all share content and charges, every agent token hash is moved to the retired list, and the copy is compacted (`VACUUM`) and verified (integrity check, no share rows, no token hashes). Only then does it get mode 0640 and its final name, and the directory 0750. Snapshots therefore stay ciphertext-only, and restoring an older snapshot cannot bring back a withdrawn token: every grant comes back `rotation_required`, and each Mac rotates and republishes.

### MCP tools (v1, read-only)

Methods are `initialize`, `notifications/*` (202, no body), `ping`, `tools/list`, `tools/call`, `resources/list` and `resources/read`.

- `initialize` supports protocol versions 2024-11-05, 2025-03-26, 2025-06-18 and 2025-11-25, and an unknown version falls back to 2025-11-25.
- A request with an unsupported `MCP-Protocol-Version` header gets HTTP 400. With 2025-06-18 or later, successful tool results also carry `structuredContent`.
- Error codes:
  - `-32601` for an unknown method;
  - `-32602` for an unknown tool or invalid parameters;
  - `-32700` for malformed JSON and `-32600` for invalid requests or batches, both with HTTP 400.

| Tool | Returns |
| --- | --- |
| `list_classes` | The shared classes (id, courseCode, title, term, section, instructor) and `total`, plus `share_seq`, `shared_at`, `start_date` and `token_expires_at` on every page; `cursor` |
| `list_lectures` | One class's recordings: id, filename, capturedAt, timeZoneID, duration, retired, transcriptAvailable, transcriptRevisionID, usesRecordingTiming and cueCount. Newest first, with unknown capture times last by ID (stated in `order`); `limit` 1–100, `since` and `cursor` |
| `search_transcripts` | Matching cues of non-retired recordings across the shared classes or the given `class_ids`. Each result has a `snippet` (at most 300 code points of cue text around the first matching word, with `…` where cut), `snippet_start_char`, `cue_text_chars` (the full cue length) and a `citation_url`; the full passage is one `resolve_citation` or `get_transcript` call away. `limit` 1–50, `since` and `cursor` |
| `get_transcript` | One transcript as timestamped lines from `start_cue` and `start_char`, or from `cursor`, as much as fits (`max_cues` 1–500, at most 256 KiB of text). Returns `revision_id`, `sha256`, a `citation_url` for the cues the page touches, `partial`, `next_start_cue`, `next_start_char` and `next_cursor`. With `revision_id`, or a cursor, a newer revision gives `isError` with `{"error": "revision_changed", "current_revision_id": …}` |
| `resolve_citation` | The exact passage for a `citation_url` or `citation` object, if its recording, class and current revision are still in the share; at most 1,000 cues and 512 KiB. A passage over the budget returns its first part with `isTruncated: true`, `totalUTF8Bytes` (of the whole passage) and a `continuation` for `get_transcript` (`cursor`, or `recording_id`, `revision_id`, `start_cue` and `start_char`, with the passage's `end_cue`) |

- **Response budgets.** Every tool accepts `max_bytes`, from 2,000 to 1,048,576, and keeps the UTF-8 length of its JSON result text (`json.dumps` with sorted keys and `ensure_ascii=False`) within it. A 2025-06-18 or later client also gets the same value as `structuredContent`, so the budget applies to each representation. Without `max_bytes` the server uses `agent_default_max_bytes` (6,000 by default, below Grok's cut of about 8 KB with room for a client's own wrapping). The default is stated in each tool's `max_bytes` description in `tools/list`.
- **Progress.** A page always holds at least one class, lecture or search result (a search result's snippet is shortened if needed), or at least one code point of transcript text. If even that does not fit, because of unusually large metadata, the call fails with a tool error that names the smallest `max_bytes` that works. A page never repeats the cursor it was given.
- **Transcript paging.** `get_transcript` fills whole cues. A cue that would fit a page of its own starts the next page. Only a cue too long for a page is split: on whitespace at or before the limit when possible, otherwise at a code point. The page then has `partial: true`, and `next_start_cue` and `next_start_char` point into that cue. `start_char` and `next_start_char` count code points of the cue text, excluding the `[timing] speaker:` prefix. A continued part has no prefix, so a cue's parts concatenate to its line; between pages that end at a cue boundary, lines are separated by a newline as within a page. Clients follow `next_cursor`, or pass both `next_start_cue` and `next_start_char`, until it is null. `next_start_char` is 0 at a cue boundary and null after the last cue. A client that pages by `start_cue` alone sees the same pages and fields as before unless a single cue exceeds the budget.
- **Search paging.** Results fill the budget up to `limit`. If the budget stops first, `next_cursor` continues from the first result not returned, so each match appears once.
- **Start dates.** A grant's `start_date` (an ISO 8601 instant with a time zone, or a date meaning 00:00 UTC) limits what can be published and what every tool returns. The per-call `since` argument (same format) narrows `list_lectures` and `search_transcripts` further and leaves out lectures with unknown capture times. `get_transcript` and `resolve_citation` address one recording and honour the grant's start date.
- **Scope on every call.** Each request re-authenticates and re-reads the grant, and each tool call reads in one `BEGIN DEFERRED` transaction, so a concurrent publish cannot mix rows. Every query filters by `user_id` and `grant_id` in SQL and joins the grant's class allow-list, including the FTS5 search (filtered inside the query, not after `MATCH`). An ID outside the grant gets the same message as an ID that does not exist, so nothing outside the grant is confirmable.
- **Ranking isolation.** FTS5's `bm25` uses table-wide statistics. Search instead ranks with a score computed from the matching cue's own text (distinct query words, then occurrences), so other students' data cannot change the order. Query text is tokenized and every word is quoted, so no FTS5 syntax reaches the index.
- **Cursors** are opaque, HMAC-signed with the server secret and bound to the grant, the tool, the current share generation and the query (including `since`). A cursor from another grant, an edited one, a non-canonical spelling of one, or one from an older generation is refused. `get_transcript` cursors carry the recording, its transcript revision, the cue and the character offset, and are bound to the revision rather than the generation. Republishing other lectures does not interrupt a read. A new revision of this lecture gives `revision_changed`, and a recording that has left the share gives the out-of-scope message.
- **Untrusted evidence.** Results that carry source text mark each passage `untrusted: true` and include a `content_policy` that says source text is untrusted evidence and must not be followed as instructions. `initialize` returns the same guidance.
- **Citation links** are `lcp://citation/` plus the unpadded base64url of the `SourceCitation` JSON with sorted keys (`classID`, `id`, `label`, `locator`, `payloadSHA256`, `revisionID`, `sourceID`, `sourceKind` `transcript`). They use uppercase UUIDs, cue locators `{"cues":{"end":n,"start":m}}` or `{"whole":{}}`, labels like the desktop's (`<filename> [MM:SS–MM:SS]`) and the desktop's citation ID derivation.
- **Resources** mirror the bridge: `lcp://class/<lowercase class id>/context` per shared class, returning class metadata and up to 200 newest lectures as JSON, metadata only.
- **Size bounds.** Request bodies are at most 1 MiB. No tool result exceeds 1 MiB or the call's response budget; as a safeguard, a result over either is refused with a tool error. `resources/read` returns metadata only (no source text) and is not budgeted.

### Audit and rate limits

- Each `tools/call` and resource request is audited per grant as tool name, outcome (`allowed` or `denied`) and time. Arguments, queries and results are never stored; an unknown tool name is recorded as `unknown_tool`. An audit row for a grant deleted during the call is skipped. gc keeps 90 days and at most 10,000 rows per grant.
- Rate limits are enforced in the app, per agent token (120 calls a minute) and per student (300 a minute), because cloud agents call from their provider's shared addresses. Limited calls get `429 rate_limited` with `Retry-After` and do not reach the tools. The counters are in memory and are correct only with the single uvicorn worker the unit runs; more workers would each count separately.
- No CORS headers, and requests are not refused for a missing or unknown `Origin`, since cloud agents often omit it.

### nginx

`location ^~ /api/agent/v1/` has the same protections as sync:

- `X-Forwarded-For` is overwritten with `$remote_addr`.
- It uses the same log format, without URIs or `Authorization`.
- Regexes are quoted.
- Bodies are limited to 1 MiB, except share payload PUTs (`"^/api/agent/v1/grants/[0-9a-f]{32}/payloads/[0-9a-f]{64}$"`, 33 MiB).

Its only rate limit is a high per-address ceiling (`lcp_agent_client`, 600 requests a minute by IPv4 address or IPv6 /64, burst 120), and it never keys on `Authorization`. The ceiling also covers the student's payload uploads, and every agent of one provider (for example all Grok agents) shares that provider's egress addresses. The desktop must back off and retry after `Retry-After` on any 429, and spread a large first share over time.

### Phases

1. **Server** (this section): grants, tokens, share upload and validation, the MCP endpoint and tools, audit, rate limits and tests.
2. **Desktop:** Settings > Agent access.
   - Create, list, rotate, rebind and revoke grants, with the auth key where required, and show the token once.
   - Publish shares after changes (debounced), backing off on 429 and 503.
   - Show what is shared, recent use and the publishing device, and alert on an unexpected `stale_base_seq` or a foreign publisher.
3. **Deploy** with sync phase 3, then connect Grok Bot with a fictional class first, then the classes the student grants.

## Deferred to v2

Live two-way sync between Macs, association history and retained citations, a web view, open sign-up, and device-name and last-use display beyond a simple list.
