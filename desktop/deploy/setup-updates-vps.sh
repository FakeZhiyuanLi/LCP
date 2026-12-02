#!/usr/bin/env bash
# One-time, idempotent setup of the LCP Desktop update feed on a Linux host with
# systemd and nginx. Review before running. Run as root:
#
#   sudo ./setup-updates-vps.sh <domain> <updates-dir> <deploy-user>
#
#   domain        the server_name of the existing HTTPS server block, e.g. lcp.betanine.dev
#   updates-dir   absolute path of the folder nginx serves at https://<domain>/updates/,
#                 matching ^/[A-Za-z0-9._/-]+$; created if absent, owned by deploy-user
#   deploy-user   the existing account publish_update.py connects as over SSH
#
# It
#   1. creates the updates folder (0755, owned by the deploy user);
#   2. renders updates-nginx-location.conf, tests it with `nginx -t` inside a
#      throwaway server block and installs it as /etc/nginx/snippets/lcp-updates.conf;
#   3. adds `include snippets/lcp-updates.conf;` to the one HTTPS server block for
#      <domain>, after backing that file up under /var/backups/lcp-updates/, and
#      restores the backup if `nginx -t` then fails;
#   4. enables TCP BBR: checks that tcp_bbr is available, writes
#      /etc/sysctl.d/90-lcp-bbr.conf (fq + bbr), applies it with `sysctl --system`
#      and prints the values before and after;
#   5. reloads nginx only after `nginx -t` passes.
# Running it again changes nothing that is already in place.
set -euo pipefail

die() { echo "setup-updates-vps: $*" >&2; exit 1; }

[[ "$#" -eq 3 ]] || die "usage: $0 <domain> <updates-dir> <deploy-user>"
[[ "${EUID}" -eq 0 ]] || die "run as root (sudo)"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOMAIN="$1"
UPDATES_DIR="$2"
DEPLOY_USER="$3"
SNIPPET=/etc/nginx/snippets/lcp-updates.conf
INCLUDE_LINE="include snippets/lcp-updates.conf;"
BACKUPS=/var/backups/lcp-updates
SYSCTL_FILE=/etc/sysctl.d/90-lcp-bbr.conf
MODULES_FILE=/etc/modules-load.d/lcp-bbr.conf

while [[ "${UPDATES_DIR}" == */ && "${UPDATES_DIR}" != / ]]; do UPDATES_DIR="${UPDATES_DIR%/}"; done
[[ "${DOMAIN}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "invalid domain"
[[ "${UPDATES_DIR}" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "updates-dir must match ^/[A-Za-z0-9._/-]+\$"
case "${UPDATES_DIR}/" in
    *//* | */./* | */../*) die "updates-dir must not contain empty, . or .. components" ;;
esac
for denied in / /bin /boot /dev /etc /home /lib /opt /proc /root /run /sbin /srv /sys /tmp /usr /var /var/www /var/tmp; do
    [[ "${UPDATES_DIR}" == "${denied}" ]] && die "refusing system directory ${UPDATES_DIR}"
done
for prefix in /etc /usr /proc /sys /dev /boot /run /tmp /var/tmp /root; do
    [[ "${UPDATES_DIR}" == "${prefix}/"* ]] && die "refusing a folder under ${prefix}"
done
[[ "${DEPLOY_USER}" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "invalid deploy user"
id -u "${DEPLOY_USER}" >/dev/null 2>&1 || die "user ${DEPLOY_USER} does not exist"
[[ "${DEPLOY_USER}" != root ]] || die "use an unprivileged deploy user, not root"
DEPLOY_GROUP="$(id -gn "${DEPLOY_USER}")"
command -v nginx >/dev/null || die "nginx is not installed"
command -v python3 >/dev/null || die "python3 is needed to edit the server block"
[[ -f "${SCRIPT_DIR}/updates-nginx-location.conf" ]] || die "missing updates-nginx-location.conf next to this script"

echo "== updates folder ${UPDATES_DIR}"
if [[ -L "${UPDATES_DIR}" ]]; then
    die "${UPDATES_DIR} is a symlink; use the real path"
elif [[ ! -e "${UPDATES_DIR}" ]]; then
    install -d -m 755 -o "${DEPLOY_USER}" -g "${DEPLOY_GROUP}" "${UPDATES_DIR}"
elif [[ ! -d "${UPDATES_DIR}" ]]; then
    die "${UPDATES_DIR} exists and is not a directory"
elif [[ "$(stat -c %U "${UPDATES_DIR}")" != "${DEPLOY_USER}" ]]; then
    die "${UPDATES_DIR} exists but is owned by $(stat -c %U "${UPDATES_DIR}"), not ${DEPLOY_USER}; choose another path"
else
    chmod 755 "${UPDATES_DIR}"
    echo "   keeping the existing folder"
fi
# nginx's worker must be able to traverse every parent directory.
parent="$(dirname "${UPDATES_DIR}")"
while [[ "${parent}" != / ]]; do
    [[ "$(( 0$(stat -c %a "${parent}") & 01 ))" -ne 0 ]] ||
        echo "   warning: ${parent} is not searchable by other users; nginx may answer 403 for /updates/"
    parent="$(dirname "${parent}")"
done

render() {  # render <destination>; the path was validated above
    sed -e "s|@UPDATES_DIR@|${UPDATES_DIR}|g" "${SCRIPT_DIR}/updates-nginx-location.conf" >"$1"
}

echo "== nginx snippet ${SNIPPET}"
# Test the rendered snippet inside a throwaway server block before anything includes it.
CHECK_DIR="$(mktemp -d)"
trap 'rm -rf "${CHECK_DIR}"' EXIT
render "${CHECK_DIR}/lcp-updates.conf"
cat >"${CHECK_DIR}/nginx.conf" <<CONF
pid ${CHECK_DIR}/nginx.pid;
error_log ${CHECK_DIR}/error.log;
events {
}
http {
    server {
        listen 127.0.0.1:8;
        server_name lcp-updates-config-check.invalid;
        include ${CHECK_DIR}/lcp-updates.conf;
    }
}
CONF
nginx -t -q -c "${CHECK_DIR}/nginx.conf" || die "the update snippet fails nginx -t inside a test server block; nothing was installed"
install -d -m 755 /etc/nginx/snippets
install -d -m 700 "${BACKUPS}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
SNIPPET_BACKUP=
if [[ -f "${SNIPPET}" ]]; then
    if cmp -s "${CHECK_DIR}/lcp-updates.conf" "${SNIPPET}"; then
        echo "   unchanged"
    else
        SNIPPET_BACKUP="${BACKUPS}/lcp-updates.conf.${STAMP}"
        cp -p "${SNIPPET}" "${SNIPPET_BACKUP}"
    fi
fi
install -m 644 -o root -g root "${CHECK_DIR}/lcp-updates.conf" "${SNIPPET}"
if ! nginx -t; then
    if [[ -n "${SNIPPET_BACKUP}" ]]; then cp -p "${SNIPPET_BACKUP}" "${SNIPPET}"; fi
    die "nginx -t failed after installing the snippet; restored the previous snippet and did not reload"
fi

echo "== include in the HTTPS server block for ${DOMAIN}"
# Exactly one HTTPS server block may name the domain. Files are matched by
# server_name. On Debian and Ubuntu every sites-enabled entry is a symlink, which
# only `grep -R` follows while recursing; a symlinked file is edited at its target.
mapfile -t CANDIDATES < <(grep -RlsE "server_name[^;]*[[:space:]]${DOMAIN//./\\.}[[:space:];]" \
    /etc/nginx/sites-enabled /etc/nginx/conf.d /etc/nginx/nginx.conf 2>/dev/null | xargs -r -n1 readlink -f | sort -u)
[[ "${#CANDIDATES[@]}" -eq 1 ]] ||
    die "expected one nginx file with server_name ${DOMAIN}, found ${#CANDIDATES[@]}; add '${INCLUDE_LINE}' to its HTTPS server block by hand"
SITE="${CANDIDATES[0]}"
if grep -qsE "^[[:space:]]*include[[:space:]]+snippets/lcp-updates\.conf;" "${SITE}"; then
    echo "   ${SITE} already includes the snippet"
else
    SITE_BACKUP="${BACKUPS}/$(basename "${SITE}").${STAMP}"
    cp -p "${SITE}" "${SITE_BACKUP}"
    echo "   backup: ${SITE_BACKUP}"
    python3 - "${SITE}" "${DOMAIN}" "${INCLUDE_LINE}" <<'PY'
import re, sys
path, domain, line = sys.argv[1:]
lines = open(path).read().splitlines(keepends=True)

def code(raw):
    """A line without quoted strings and comments, for counting braces."""
    raw = re.sub(r'"(?:[^"\\]|\\.)*"|\'(?:[^\'\\]|\\.)*\'', '""', raw)
    return raw.split("#", 1)[0]

# Server blocks by brace depth: (first line, last line).
blocks, stack, depth = [], [], 0
for number, raw in enumerate(lines):
    for token in re.findall(r"\bserver\s*\{|[{}]", code(raw)):
        if token.startswith("server"):
            stack.append((number, depth))
            depth += 1
        elif token == "{":
            depth += 1
        else:
            depth -= 1
            if stack and stack[-1][1] == depth:
                blocks.append((stack.pop()[0], number))

def https_for_domain(start, end):
    body = "".join(code(l) for l in lines[start:end + 1])
    names = re.search(r"\bserver_name([^;]*);", body)
    listens = re.findall(r"\blisten([^;]*);", body)
    return bool(names) and domain in names.group(1).split() and any(re.search(r"\b443\b|\bssl\b", l) for l in listens)

matches = [(s, e) for s, e in blocks if https_for_domain(s, e)]
if len(matches) != 1:
    sys.exit(f"expected one HTTPS server block for {domain} in {path}, found {len(matches)}")
start, end = matches[0]
for index in range(start, end + 1):
    if re.match(r"\s*server_name\b", lines[index]):
        indent = re.match(r"\s*", lines[index]).group(0)
        lines.insert(index + 1, f"{indent}{line}\n")
        break
else:
    sys.exit("no server_name line in the server block")
open(path, "w").write("".join(lines))
PY
    if ! nginx -t; then
        cp -p "${SITE_BACKUP}" "${SITE}"
        nginx -t -q || echo "   warning: nginx -t still fails after restoring ${SITE}; it failed before this script ran"
        die "nginx -t failed with the include line; restored ${SITE} from ${SITE_BACKUP} and did not reload"
    fi
    echo "   added '${INCLUDE_LINE}' to ${SITE}"
fi

echo "== TCP BBR"
echo "   before: $(sysctl -n net.core.default_qdisc) / $(sysctl -n net.ipv4.tcp_congestion_control)"
if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then
    modprobe tcp_bbr 2>/dev/null || true
fi
if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then
    if [[ -d /sys/module/tcp_bbr ]]; then
        printf 'tcp_bbr\n' >"${MODULES_FILE}.tmp"
        install -m 644 -o root -g root "${MODULES_FILE}.tmp" "${MODULES_FILE}"
        rm -f "${MODULES_FILE}.tmp"
    fi
    printf '%s\n' '# LCP: fair queueing with BBR congestion control (setup-updates-vps.sh).' \
        'net.core.default_qdisc = fq' 'net.ipv4.tcp_congestion_control = bbr' >"${SYSCTL_FILE}.tmp"
    install -m 644 -o root -g root "${SYSCTL_FILE}.tmp" "${SYSCTL_FILE}"
    rm -f "${SYSCTL_FILE}.tmp"
    sysctl --system >/dev/null
    echo "   after:  $(sysctl -n net.core.default_qdisc) / $(sysctl -n net.ipv4.tcp_congestion_control)"
else
    echo "   warning: this kernel offers no tcp_bbr ($(cat /proc/sys/net/ipv4/tcp_available_congestion_control)); left unchanged"
fi

echo "== reload nginx"
nginx -t -q || die "nginx -t failed; not reloading"
systemctl reload nginx

echo "== done"
echo "Folder: ${UPDATES_DIR} (owner ${DEPLOY_USER}). Publish with desktop/scripts/publish_update.py on the build Mac."
echo "Check: curl -sI https://${DOMAIN}/updates/appcast.xml   (404 until the first publish)"
echo "       curl -sI https://${DOMAIN}/updates/               (always 404)"
