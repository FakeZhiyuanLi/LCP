#!/usr/bin/env bash
# Write one LCP Sync backup snapshot and keep the newest few.
#
#   backup.sh <snapshot-dir>
#
# Runs as the service user (the nightly maintenance unit calls it). Each snapshot
# is a new directory <snapshot-dir>/<UTC timestamp>/ holding:
#   lcp-sync.sqlite3   a SQLite online backup (.backup), written first
#   blobs/             hard links to the immutable blob files at that moment
#   COMPLETE           written last
# `lcp-sync backup` holds the maintenance lock, so blob GC pauses meanwhile.
# <snapshot-dir>/latest points at the newest complete snapshot.
#
# Environment: LCP_SYNC (the lcp-sync command), KEEP (snapshots to keep, default 3).
#
# Pulling to another host (run there, not here). Pull as a dedicated account that
# can read snapshots/ and nothing else, never as root:
#   sudo useradd --system --create-home --shell /bin/sh --groups lcpsync lcpsync-pull
#   # authorized_keys of lcpsync-pull, one line:
#   command="rrsync -ro <data-dir>/snapshots",restrict ssh-ed25519 AAAA... backup-puller
# setup-vps.sh makes the data directory 0710 (the lcpsync group may pass through
# but not list it), snapshots/ 0750, and `lcp-sync backup` writes each snapshot
# with 0750 directories and 0640 files. The database, server secret and live
# blobs/ (0700) stay unreadable to the group. If you prefer ACLs, grant the same
# access with setfacl: --x on <data-dir> and r-X on snapshots/ for lcpsync-pull.
# Then, nightly on the backup host:
#   DEST=<backup-root>/lcp-sync
#   today=$(date -u +%Y-%m-%d)
#   rsync -a --delete --link-dest="${DEST}/latest" \
#       lcpsync-pull@<vps-host>:latest/ "${DEST}/${today}.partial/"
#   test -f "${DEST}/${today}.partial/COMPLETE" && \
#       mv "${DEST}/${today}.partial" "${DEST}/${today}" && \
#       ln -sfn "${today}" "${DEST}/latest"
# Unchanged blobs become hard links to the previous day's copy. Everything pulled
# is ciphertext plus login hashes; keep the backup root private anyway.
#
# Restoring the whole server: stop lcp-sync, copy a snapshot's lcp-sync.sqlite3
# and blobs/ into the data directory, run `lcp-sync epoch rotate`, start lcp-sync.
# Snapshots exclude the server secret. Keep the original file; if it is lost,
# `lcp-sync init` creates a new one and only the fake prelogin salts change.
# To restore one account instead, use `lcp-sync export-user` / `import-user`.
set -euo pipefail

SNAPSHOTS=${1:?usage: backup.sh <snapshot-dir>}
LCP_SYNC=${LCP_SYNC:-lcp-sync}
KEEP=${KEEP:-3}
[[ ${KEEP} =~ ^[1-9][0-9]*$ ]] || { echo "backup.sh: KEEP must be a positive integer" >&2; exit 2; }

stamp=$(date -u +%Y%m%dT%H%M%SZ)
"${LCP_SYNC}" backup "${SNAPSHOTS}/${stamp}"
ln -sfn "${stamp}" "${SNAPSHOTS}/latest.tmp"
mv -Tf "${SNAPSHOTS}/latest.tmp" "${SNAPSHOTS}/latest"

mapfile -t snapshots < <(find "${SNAPSHOTS}" -mindepth 1 -maxdepth 1 -type d -name '2*Z' | sort)
excess=$(( ${#snapshots[@]} - KEEP ))
for (( i = 0; i < excess; i++ )); do
    rm -rf -- "${snapshots[i]}"
done
