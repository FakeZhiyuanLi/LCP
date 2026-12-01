#!/usr/bin/env bash
# One-time, idempotent setup of LCP Sync on a Linux host with systemd and nginx.
# Review before running. Run as root:
#
#   sudo ./setup-vps.sh <domain> <data-dir> <checkout-path>
#
#   domain         the HTTPS server_name whose server block will include the snippet
#   data-dir       a new path, or an existing directory lcpsync already owns, for
#                  the database, server secret, blobs, agent-shares and snapshots
#   checkout-path  absolute path of this repository's checkout
#
# Both paths must match ^/[A-Za-z0-9._/-]+$ and may not be a system directory such
# as /srv or /var. The data directory may not be under /etc, /usr, /home, /root,
# /run, /tmp, /var/tmp, /proc, /sys, /dev, /boot, /opt/lcp-sync, /etc/lcp-sync or
# /run/lcp-sync (checked before and after resolving symlinks); an existing data
# directory must already be owned by lcpsync, and one directly under / is refused.
#
# Optional environment: LCP_SYNC_PYTHON (default python3.12),
# LCP_SYNC_NGINX_GROUP (group of the socket, default www-data).
#
# Socket group. Any process in the socket's group can connect and choose the
# client address the app sees. On many hosts www-data is shared with PHP-FPM and
# other sites, so prefer a dedicated group that only the nginx worker user is in:
#   sudo groupadd --system lcpsync-proxy
#   sudo usermod -aG lcpsync-proxy <nginx worker user, e.g. www-data>
#   sudo systemctl restart nginx
#   sudo LCP_SYNC_NGINX_GROUP=lcpsync-proxy ./setup-vps.sh ...
# This isolates the socket only if no other service runs as the nginx worker user
# itself; give PHP-FPM pools and other apps their own users.
#
# It creates the lcpsync system user, installs a hash-pinned virtual environment
# and the server code under /opt/lcp-sync, writes /etc/lcp-sync/config.toml only
# if absent, runs `lcp-sync init`, installs the systemd socket, service and
# maintenance timer, installs the nginx files, runs `nginx -t`, and reloads nginx
# only if the test passes. The app listens only on a Unix socket that nginx's
# group can open; no TCP port is used. It never edits your nginx server block,
# never creates invites and never overwrites the config.
set -euo pipefail

die() { echo "setup-vps: $*" >&2; exit 1; }

[[ "$#" -eq 3 ]] || die "usage: $0 <domain> <data-dir> <checkout-path>"
[[ "${EUID}" -eq 0 ]] || die "run as root (sudo)"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=check-paths.sh
. "${SCRIPT_DIR}/check-paths.sh"

DOMAIN="$1"
DATA_DIR="$(normalize_path "$2")"
CHECKOUT="$(normalize_path "$3")"
PYTHON="${LCP_SYNC_PYTHON:-python3.12}"
NGINX_GROUP="${LCP_SYNC_NGINX_GROUP:-www-data}"
SERVICE_USER="lcpsync"
PREFIX="/opt/lcp-sync"
CONFIG_DIR="/etc/lcp-sync"
CONFIG="${CONFIG_DIR}/config.toml"
SOCKET="/run/lcp-sync/sync.sock"
DEPLOY="${CHECKOUT}/sync/deploy"

[[ "${DOMAIN}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "invalid domain"
check_data_dir "${DATA_DIR}" "${SERVICE_USER}" || exit 1
check_checkout "${CHECKOUT}" || exit 1
[[ "${NGINX_GROUP}" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "invalid LCP_SYNC_NGINX_GROUP"
getent group "${NGINX_GROUP}" >/dev/null || die "group ${NGINX_GROUP} does not exist; set LCP_SYNC_NGINX_GROUP"
if [[ "${NGINX_GROUP}" == "www-data" ]]; then
    echo "setup-vps: note: the socket group is www-data; see the header for a dedicated group" >&2
fi
command -v nginx >/dev/null || die "nginx is not installed"
command -v "${PYTHON}" >/dev/null || die "${PYTHON} not found; set LCP_SYNC_PYTHON"
"${PYTHON}" -c 'import sys; raise SystemExit(sys.version_info < (3, 12))' || die "Python 3.12 or newer is required"

render() {  # render <template> <destination> <mode>; values are validated above
    local tmp
    tmp="$(mktemp)"
    sed -e "s|@PREFIX@|${PREFIX}|g" -e "s|@CONFIG@|${CONFIG}|g" -e "s|@DATA_DIR@|${DATA_DIR}|g" \
        -e "s|@SOCKET@|${SOCKET}|g" -e "s|@NGINX_GROUP@|${NGINX_GROUP}|g" "$1" >"${tmp}"
    install -m "$3" -o root -g root "${tmp}" "$2"
    rm -f "${tmp}"
}

echo "== service user"
if ! id -u "${SERVICE_USER}" >/dev/null 2>&1; then
    useradd --system --user-group --home-dir "${DATA_DIR}" --no-create-home \
        --shell /usr/sbin/nologin "${SERVICE_USER}"
fi
# 0710: the lcpsync group may traverse to snapshots/ (0750) but not list or read the rest.
# Every chown/chmod below goes through safe_dir_mode, which re-checks first.
check_data_dir "${DATA_DIR}" "${SERVICE_USER}" || exit 1
if [[ ! -e "${DATA_DIR}" && ! -L "${DATA_DIR}" ]]; then
    install -d -m 710 -o "${SERVICE_USER}" -g "${SERVICE_USER}" "${DATA_DIR}"
fi
safe_dir_mode "${DATA_DIR}" "${SERVICE_USER}" "${SERVICE_USER}" 710 || exit 1
if [[ ! -e "${DATA_DIR}/snapshots" && ! -L "${DATA_DIR}/snapshots" ]]; then
    install -d -m 750 -o "${SERVICE_USER}" -g "${SERVICE_USER}" "${DATA_DIR}/snapshots"
fi
safe_dir_mode "${DATA_DIR}/snapshots" "${SERVICE_USER}" "${SERVICE_USER}" 750 || exit 1

echo "== virtual environment and code in ${PREFIX}"
install -d -m 755 -o root -g root "${PREFIX}" "${PREFIX}/bin" "${PREFIX}/app"
[[ -x "${PREFIX}/venv/bin/python" ]] || "${PYTHON}" -m venv "${PREFIX}/venv"
"${PREFIX}/venv/bin/python" -m pip install --quiet --require-hashes --no-deps \
    -r "${CHECKOUT}/sync/requirements.lock"
rm -rf "${PREFIX}/app/lcp_sync.new"
cp -R "${CHECKOUT}/sync/lcp_sync" "${PREFIX}/app/lcp_sync.new"
find "${PREFIX}/app/lcp_sync.new" -name '__pycache__' -prune -exec rm -rf {} +
chown -R root:root "${PREFIX}/app/lcp_sync.new"
chmod -R u=rwX,go=rX "${PREFIX}/app/lcp_sync.new"
rm -rf "${PREFIX}/app/lcp_sync.old"
if [[ -d "${PREFIX}/app/lcp_sync" ]]; then
    mv "${PREFIX}/app/lcp_sync" "${PREFIX}/app/lcp_sync.old"
fi
mv "${PREFIX}/app/lcp_sync.new" "${PREFIX}/app/lcp_sync"
rm -rf "${PREFIX}/app/lcp_sync.old"

cat >"${PREFIX}/bin/lcp-sync.tmp" <<EOF
#!/bin/sh
# Run as the service user: sudo -u ${SERVICE_USER} ${PREFIX}/bin/lcp-sync <command>
export LCP_SYNC_CONFIG="${CONFIG}"
export PYTHONPATH="${PREFIX}/app"
exec "${PREFIX}/venv/bin/python" -m lcp_sync "\$@"
EOF
install -m 755 -o root -g root "${PREFIX}/bin/lcp-sync.tmp" "${PREFIX}/bin/lcp-sync"
rm -f "${PREFIX}/bin/lcp-sync.tmp"
install -m 755 -o root -g root "${DEPLOY}/backup.sh" "${PREFIX}/bin/backup.sh"

echo "== configuration ${CONFIG}"
install -d -m 750 -o root -g "${SERVICE_USER}" "${CONFIG_DIR}"
if [[ ! -f "${CONFIG}" ]]; then
    cat >"${CONFIG}.tmp" <<EOF
# LCP Sync server configuration. Invites are refused until privacy_notice_url is set
# (except one bootstrap invite for the operator's own first account).
data_dir = "${DATA_DIR}"
socket_path = "${SOCKET}"
server_secret_file = "${DATA_DIR}/server-secret"
quota_bytes = 262144000
privacy_notice_url = ""

[argon2]
time_cost = 3
memory_cost_kib = 65536
parallelism = 1
EOF
    install -m 640 -o root -g "${SERVICE_USER}" "${CONFIG}.tmp" "${CONFIG}"
    rm -f "${CONFIG}.tmp"
else
    echo "   keeping the existing configuration"
fi

echo "== database and server secret"
# agent-shares/ holds only in-progress share uploads; 0700, owned by the service user.
if [[ ! -e "${DATA_DIR}/agent-shares" && ! -L "${DATA_DIR}/agent-shares" ]]; then
    install -d -m 700 -o "${SERVICE_USER}" -g "${SERVICE_USER}" "${DATA_DIR}/agent-shares"
fi
safe_dir_mode "${DATA_DIR}/agent-shares" "${SERVICE_USER}" "${SERVICE_USER}" 700 || exit 1
runuser -u "${SERVICE_USER}" -- "${PREFIX}/bin/lcp-sync" init
safe_dir_mode "${DATA_DIR}/agent-shares" "${SERVICE_USER}" "${SERVICE_USER}" 700 || exit 1

echo "== systemd units"
render "${DEPLOY}/lcp-sync.socket" /etc/systemd/system/lcp-sync.socket 644
render "${DEPLOY}/lcp-sync.service" /etc/systemd/system/lcp-sync.service 644
render "${DEPLOY}/lcp-sync-maintenance.service" /etc/systemd/system/lcp-sync-maintenance.service 644
install -m 644 -o root -g root "${DEPLOY}/lcp-sync-maintenance.timer" /etc/systemd/system/lcp-sync-maintenance.timer
systemctl daemon-reload
systemctl enable lcp-sync.socket lcp-sync.service lcp-sync-maintenance.timer
systemctl restart lcp-sync.socket
systemctl restart lcp-sync.service
systemctl start lcp-sync-maintenance.timer

echo "== nginx"
# First test the rendered files inside a throwaway server block, so a broken snippet
# is caught now, before anything includes it from a real server block.
CHECK_DIR="$(mktemp -d)"
render "${DEPLOY}/nginx-http.conf" "${CHECK_DIR}/lcp-sync-http.conf" 644
render "${DEPLOY}/nginx-location.conf" "${CHECK_DIR}/lcp-sync.conf" 644
if ! bash "${DEPLOY}/nginx-check.sh" "${CHECK_DIR}/lcp-sync-http.conf" "${CHECK_DIR}/lcp-sync.conf"; then
    rm -rf "${CHECK_DIR}"
    die "the LCP Sync nginx files fail nginx -t inside a test server block; nothing was installed"
fi
rm -rf "${CHECK_DIR}"
install -d -m 755 /etc/nginx/snippets /etc/nginx/conf.d
NGINX_FILES=(/etc/nginx/conf.d/lcp-sync-http.conf /etc/nginx/snippets/lcp-sync.conf)
BACKUP_DIR="$(mktemp -d)"
for file in "${NGINX_FILES[@]}"; do
    if [[ -f "${file}" ]]; then
        cp -p "${file}" "${BACKUP_DIR}/$(basename "${file}")"
    fi
done
render "${DEPLOY}/nginx-http.conf" /etc/nginx/conf.d/lcp-sync-http.conf 644
render "${DEPLOY}/nginx-location.conf" /etc/nginx/snippets/lcp-sync.conf 644
if ! nginx -t; then
    for file in "${NGINX_FILES[@]}"; do
        saved="${BACKUP_DIR}/$(basename "${file}")"
        if [[ -f "${saved}" ]]; then cp -p "${saved}" "${file}"; else rm -f "${file}"; fi
    done
    rm -rf "${BACKUP_DIR}"
    die "nginx -t failed; restored the previous LCP Sync nginx files and did not reload"
fi
rm -rf "${BACKUP_DIR}"
systemctl reload nginx
DOMAIN_PATTERN="server_name[^;]*[[:space:]]${DOMAIN//./\\.}[[:space:];]"
if ! grep -rqsE "${DOMAIN_PATTERN}" /etc/nginx/; then
    echo "   warning: no nginx server block names ${DOMAIN}"
elif ! grep -rqs "include[[:space:]]*snippets/lcp-sync.conf" /etc/nginx/; then
    echo "   add this line inside the HTTPS server block for ${DOMAIN}, then rerun this script:"
    echo "       include snippets/lcp-sync.conf;"
fi

echo "== done"
echo "Local health: curl -s --unix-socket ${SOCKET} http://localhost/api/sync/v1/health"
echo "Public health: curl -s https://${DOMAIN}/api/sync/v1/health"
echo "First account: sudo -u ${SERVICE_USER} ${PREFIX}/bin/lcp-sync invite create --bootstrap"
echo "Other students: set privacy_notice_url in ${CONFIG}, restart lcp-sync, then"
echo "      sudo -u ${SERVICE_USER} ${PREFIX}/bin/lcp-sync invite create"
