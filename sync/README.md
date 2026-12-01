# LCP Sync server

LCP Sync stores encrypted backups of LCP Desktop libraries on a host you run. The Mac encrypts every transcript payload and backup manifest before upload. The server keeps opaque blobs, the order of backups (generations), and the account data needed to sign in. It never decrypts anything. A student restores a backup into a fresh library on any Mac. [Design](../docs/sync-design.md)

The server is optional. LCP Desktop and the lecture worker work without it.

## What the server does

- **Accounts by invite.** The operator creates invite codes from the CLI. Invites are refused until a privacy-notice URL is configured, except one bootstrap invite for the operator's own first account while no account exists. The server stores an Argon2id hash of the auth key the Mac derives from the password, the salt, and two wraps of the data key. It never receives the password or the data key.
- **Device tokens.** `lcps_` tokens, stored as SHA-256 digests, expire after 90 idle days and after one year. Changing the password, revoking a device, expiring generations, deleting a library's backups and deleting the account all require the current auth key. Wrong keys there back off per user, and 10 in a row revoke the calling token.
- **Hashing limits.** At most two Argon2id hashes run at once, and one slot is reserved for token holders and for logins that present a login marker from an earlier sign-in. Login, register and reset share budgets per client IP or IPv6 /64 and per IPv6 /48. Login backs off per account and client prefix and per account alone; a login marker skips the per-account backoff, so an attack cannot lock the student out.
- **Blobs.** `PUT` verifies that the blob ID is the SHA-256 of the bytes, enforces the size limit before and while reading, and writes through an fsynced temp file. It then inserts the row and charges the per-account quota in one transaction. Uploads stop with 507 when free disk space falls below 15%.
- **Generations.** One backup is a manifest blob plus every blob it references. The server checks that all of them exist, assigns the next sequence number in one transaction, and refuses a stale base with 409. The server never expires generations by itself; the student expires them with the auth key. `lcp-sync gc` removes blobs no generation references after 24 hours, files left without a row, and stale temp files, and it recomputes every account's usage.
- **Isolation.** Every query goes through a data-access layer bound to the user of the verified token. Blob files live under `blobs/<user>/<library>/`.
- **Logging.** One line per request with the route template, user ID, status and sizes. Tokens, codes, keys, salts, wraps and blob IDs are never logged.

## Configuration

The server reads a TOML file named by the `LCP_SYNC_CONFIG` environment variable. Keep it outside the checkout. [Example](deploy/config.example.toml)

| Key | Default | Meaning |
| --- | --- | --- |
| `data_dir` | required | Absolute path for the database, blobs and backup snapshots |
| `socket_path` | `/run/lcp-sync/sync.sock` | Unix socket the server listens on; under systemd the socket unit creates it |
| `host`, `port` | `127.0.0.1`, unset | Tests and local development only: loopback TCP (`127.0.0.1` or `::1`) instead of the socket |
| `server_secret_file` | `<data_dir>/server-secret` | HMAC key for fake prelogin salts and backoff keys |
| `quota_bytes` | 250 MiB | Storage per account |
| `privacy_notice_url` | empty | An `https://` URL; while empty, only a bootstrap invite works |
| `[argon2]` | 3 iterations, 64 MiB, 1 lane | Server-side hashing of received auth keys |

## Operator CLI

Run every command as the user that owns `data_dir`; the CLI refuses otherwise, so root never leaves files the service cannot open.

```sh
export LCP_SYNC_CONFIG=/path/to/config.toml
lcp-sync init                                  # data dir (700 if new), database and secret (600)
lcp-sync serve                                 # systemd socket, else socket_path (0660), else test TCP
lcp-sync invite create [--bootstrap]           # prints a 7-day code once; --bootstrap only before any account
lcp-sync reset create <username> --identity-check "<how you verified them>"
lcp-sync account cancel-delete <username>
lcp-sync account purge-due                     # hard-delete accounts past the 7-day hold
lcp-sync gc                                    # orphans, rowless files, temp files; reconciles usage
lcp-sync backup <new-directory>                # SQLite backup plus hard-linked blobs
lcp-sync export-user <username> <archive.tar>  # one account, mode 600
lcp-sync import-user <archive.tar> [--replace]
lcp-sync stats
lcp-sync epoch rotate                          # after restoring the whole database
```

An export contains the account's login hash and wrapped keys along with its ciphertext. Keep it private. `import-user` validates the whole archive, including every blob digest, before it changes anything, then moves that account's epoch so only its Macs re-upload a complete generation. Device tokens are not exported, so the student signs in again.

## Tests

The suite uses temporary directories and fictional accounts only. The setup-script path checks need `bash` and create short-lived directories under `/tmp`. From the repository root, with Python 3.12 or newer:

```sh
python3.12 -m venv /path/outside/the/checkout/venv
/path/outside/the/checkout/venv/bin/python -m pip install -e './sync[test]'
/path/outside/the/checkout/venv/bin/python -m pytest sync/tests -q
```

To regenerate the pinned runtime dependencies for Linux x86_64 and CPython 3.12:

```sh
uv pip compile sync/pyproject.toml --generate-hashes --python-version 3.12 \
  --python-platform x86_64-unknown-linux-gnu -o sync/requirements.lock
```

## Deployment

The scripts in [deploy](deploy) target a Linux host with systemd, nginx and an existing HTTPS server block. Read them before you run anything.

1. Copy or clone this repository to the host. Install Python 3.12 or newer.
2. Run the setup script as root. It creates the `lcpsync` user, installs the hash-pinned dependencies and the server code under `/opt/lcp-sync`, writes `/etc/lcp-sync/config.toml` only if it is absent, runs `lcp-sync init`, installs the [socket](deploy/lcp-sync.socket) (mode 0660, nginx's group), the hardened [service](deploy/lcp-sync.service) and the nightly [maintenance timer](deploy/lcp-sync-maintenance.timer), installs the [nginx files](deploy/nginx-location.conf), and reloads nginx only if `nginx -t` passes. The data directory must be new, empty or already owned by `lcpsync`, and system directories such as `/srv` or `/var` are refused. The script tests the nginx files with `nginx -t` inside a throwaway server block before installing them. Any process in the socket's group can connect, so prefer a dedicated group that only the nginx worker user is in (`groupadd --system lcpsync-proxy`, `usermod -aG lcpsync-proxy <nginx worker user>`) and pass it as `LCP_SYNC_NGINX_GROUP`; the header of the script explains this. The data directory must be a new path outside system locations or a directory `lcpsync` already owns.

   ```sh
   sudo sync/deploy/setup-vps.sh <your-domain> <data-dir> <checkout-path>
   ```

3. Add `include snippets/lcp-sync.conf;` inside the HTTPS server block for your domain, then run the script again. The location proxies to the Unix socket, overwrites `X-Forwarded-For`, allows 33 MiB bodies only on blob uploads and 1 MiB elsewhere, rate-limits `/auth/` only (IPv6 by /64), and logs neither URIs nor `Authorization`.
4. Check `https://<your-domain>/api/sync/v1/health`. It returns only `{"ok": true}` or `{"ok": false}`.
5. Create your own account with a bootstrap invite. It works without a privacy notice, and only while the server has no account:

   ```sh
   sudo -u lcpsync /opt/lcp-sync/bin/lcp-sync invite create --bootstrap
   ```

6. Before inviting students, publish your privacy notice, set `privacy_notice_url`, restart the service and create their invites:

   ```sh
   sudo systemctl restart lcp-sync
   sudo -u lcpsync /opt/lcp-sync/bin/lcp-sync invite create
   ```

The maintenance timer purges accounts past their hold, collects orphan blobs and writes a snapshot with [backup.sh](deploy/backup.sh). That script documents a read-only `rsync --link-dest` pull by a dedicated account in the `lcpsync` group, which can read only `snapshots/`, and the restore steps. Snapshots exclude the server secret.

Updating the code: run the setup script again from the new checkout. It replaces the code under `/opt/lcp-sync`, keeps the configuration and data, and restarts the service.
