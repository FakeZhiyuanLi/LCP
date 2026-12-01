# Path rules for setup-vps.sh. Source this file. Each check prints the reason to
# stderr and returns 1 when it refuses. Compatible with bash 3.2 and later; paths
# are resolved with `cd -P` / `pwd -P`, so no GNU realpath is needed.

# Exact paths refused for both the data directory and the checkout.
LCP_SYNC_DENIED_PATHS="/ /srv /var /var/www /home /tmp /etc /opt /usr"
# Prefixes refused, with everything under them, for the data directory. The last
# three are where setup-vps.sh installs code, configuration and the socket; the
# /private ones are the macOS spellings of /etc, /tmp and /var/tmp.
LCP_SYNC_DENIED_PREFIXES="/etc /usr /home /root /run /tmp /var/tmp /proc /sys /dev /boot
/private/etc /private/tmp /private/var/tmp /opt/lcp-sync /etc/lcp-sync /run/lcp-sync"

_lcp_refuse() {
    echo "setup-vps: $*" >&2
    return 1
}

# Print the path without trailing slashes ("/" stays "/").
normalize_path() {
    local path="$1"
    while [[ "${path}" == */ && "${path}" != "/" ]]; do
        path="${path%/}"
    done
    printf '%s\n' "${path}"
}

# Print the physical path: symlinks in the existing part are resolved, and the
# components that do not exist yet are appended unchanged.
resolve_path() {
    local path rest="" base
    path="$(normalize_path "$1")"
    while [[ ! -d "${path}" ]]; do
        rest="/$(basename "${path}")${rest}"
        path="$(dirname "${path}")"
    done
    base="$(cd -P "${path}" && pwd -P)" || return 1
    [[ "${base}" == "/" ]] && base=""
    printf '%s\n' "${base}${rest:-/}" | sed 's|^//*|/|'
}

# Absolute, only [A-Za-z0-9._/-], no empty, "." or ".." components, not an exact denied path.
check_path_rule() {
    local path denied
    path="$(normalize_path "$1")"
    for denied in ${LCP_SYNC_DENIED_PATHS}; do
        [[ "${path}" == "${denied}" ]] && { _lcp_refuse "refusing system directory ${path}"; return 1; }
    done
    [[ "${path}" =~ ^/[A-Za-z0-9._/-]+$ ]] || { _lcp_refuse "path must match ^/[A-Za-z0-9._/-]+\$: ${path}"; return 1; }
    case "${path}/" in
        *//* | */./* | */../*) _lcp_refuse "path must not contain empty, . or .. components: ${path}"; return 1 ;;
    esac
    return 0
}

# Refuse a path equal to or under a denied prefix.
check_denied_prefix() {
    local path prefix
    path="$(normalize_path "$1")"
    for prefix in ${LCP_SYNC_DENIED_PREFIXES}; do
        if [[ "${path}" == "${prefix}" || "${path}" == "${prefix}/"* ]]; then
            _lcp_refuse "refusing ${path}: it is under ${prefix}"
            return 1
        fi
    done
    return 0
}

# An existing directory is acceptable only if it is a real directory (not a
# symlink) that the service user already owns.
check_owned_dir() {
    local path="$1" user="$2"
    if [[ -L "${path}" ]]; then
        _lcp_refuse "refusing symbolic link ${path}"
        return 1
    fi
    if [[ ! -d "${path}" ]]; then
        _lcp_refuse "${path} exists and is not a directory"
        return 1
    fi
    if [[ -z "$(find "${path}" -maxdepth 0 -user "${user}" 2>/dev/null)" ]]; then
        _lcp_refuse "${path} exists and is not owned by ${user}; create a new path or chown it yourself"
        return 1
    fi
    return 0
}

# check_data_dir <path> <service-user>
# Accept a new path outside the denied prefixes (checked before and after resolving
# symlinks), or an existing directory the service user already owns. An existing
# path directly under / is refused.
check_data_dir() {
    local path user resolved
    path="$(normalize_path "$1")"
    user="$2"
    check_path_rule "${path}" || return 1
    check_denied_prefix "${path}" || return 1
    resolved="$(resolve_path "${path}")" || { _lcp_refuse "cannot resolve ${path}"; return 1; }
    check_denied_prefix "${resolved}" || return 1
    if [[ ! -e "${path}" && ! -L "${path}" ]]; then
        return 0
    fi
    if [[ "${path#/}" != */* ]]; then
        _lcp_refuse "refusing existing top-level directory ${path}; choose a new dedicated path"
        return 1
    fi
    check_owned_dir "${path}" "${user}"
}

# safe_dir_mode <path> <user> <group> <mode>: re-check, then chown -h and chmod.
safe_dir_mode() {
    local path="$1" user="$2" group="$3" mode="$4"
    check_owned_dir "${path}" "${user}" || return 1
    chown -h "${user}:${group}" "${path}" || return 1
    chmod "${mode}" "${path}"
}

# check_checkout <path>: the path rule, and it must hold the sync/ package.
check_checkout() {
    local path
    path="$(normalize_path "$1")"
    check_path_rule "${path}" || return 1
    if [[ ! -d "${path}/sync/lcp_sync" || ! -f "${path}/sync/requirements.lock" ]]; then
        _lcp_refuse "no sync/ package under ${path}"
        return 1
    fi
    return 0
}
