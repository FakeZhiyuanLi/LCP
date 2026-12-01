#!/usr/bin/env bash
# Test rendered LCP Sync nginx files with `nginx -t` before they are installed.
#
#   nginx-check.sh <rendered lcp-sync-http.conf> <rendered lcp-sync.conf snippet>
#
# Builds a throwaway main configuration whose http block includes the http-level
# file and one server block that includes the location snippet, then runs
# `nginx -t -q -c` on it. setup-vps.sh runs this before installing anything, so a
# broken snippet fails on the first run, not after someone adds the include line.
# NGINX overrides the nginx binary (used by the test suite with a stub).
set -euo pipefail

[[ "$#" -eq 2 ]] || { echo "usage: $0 <http.conf> <snippet.conf>" >&2; exit 2; }
HTTP_CONF="$1"
SNIPPET="$2"
NGINX="${NGINX:-nginx}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

cat >"${WORK}/nginx.conf" <<CONF
pid ${WORK}/nginx.pid;
error_log ${WORK}/error.log;
events {
}
http {
    include ${HTTP_CONF};
    server {
        listen 127.0.0.1:8;
        server_name lcp-sync-config-check.invalid;
        include ${SNIPPET};
    }
}
CONF

"${NGINX}" -t -q -c "${WORK}/nginx.conf"
