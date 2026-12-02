"""Static checks of the nginx files, and the pre-install nginx -t harness (run against a stub nginx)."""

import re
import subprocess
from pathlib import Path

DEPLOY = Path(__file__).resolve().parents[1] / "deploy"


def unquoted(line: str) -> str:
    """The line with comments and quoted strings removed."""
    out, quote = [], None
    for char in line:
        if quote:
            if char == quote:
                quote = None
            continue
        if char in "\"'":
            quote = char
            continue
        if char == "#":
            break
        out.append(char)
    return "".join(out).strip()


def brace_problems(text: str) -> list[str]:
    """A '{' may only open a block (last character); a '}' may only stand alone."""
    problems = []
    for number, line in enumerate(text.splitlines(), 1):
        code = unquoted(line)
        opens = code.count("{")
        if opens > 1 or (opens == 1 and not code.endswith("{")):
            problems.append(f"{number}: {line.strip()}")
        if "}" in code and code != "}":
            problems.append(f"{number}: {line.strip()}")
    return problems


def test_lint_catches_an_unquoted_regex_with_braces() -> None:
    assert brace_problems("location ~ ^/a/[0-9a-f]{32}$ {\n}\n")
    assert not brace_problems('location ~ "^/a/[0-9a-f]{32}$" {\n}\n')


def test_no_unquoted_braces_in_nginx_files() -> None:
    files = sorted(DEPLOY.glob("*.conf"))
    assert files
    for path in files:
        assert brace_problems(path.read_text()) == [], path.name


def test_nginx_blocks_balance() -> None:
    for path in DEPLOY.glob("*.conf"):
        code = "\n".join(unquoted(line) for line in path.read_text().splitlines())
        assert code.count("{") == code.count("}"), path.name


def test_blob_location_regex_is_quoted() -> None:
    text = (DEPLOY / "nginx-location.conf").read_text()
    assert 'location ~ "^/api/sync/v1/libraries/[0-9a-f]{32}/blobs/[0-9a-f]{64}$" {' in text


def fake_nginx(tmp_path: Path, status: int) -> Path:
    capture = tmp_path / "capture"
    capture.mkdir()
    stub = tmp_path / "nginx"
    stub.write_text(
        "#!/bin/sh\n"
        f'echo "$@" > "{capture}/args"\n'
        'while [ "$#" -gt 0 ]; do\n'
        f'  if [ "$1" = "-c" ]; then cp "$2" "{capture}/main.conf"; fi\n'
        "  shift\n"
        "done\n"
        f"exit {status}\n"
    )
    stub.chmod(0o755)
    return stub


def run_check(tmp_path: Path, status: int) -> tuple[subprocess.CompletedProcess, Path]:
    http = tmp_path / "http.conf"
    snippet = tmp_path / "snippet.conf"
    http.write_text("# rendered http file\n")
    snippet.write_text("# rendered snippet\n")
    stub = fake_nginx(tmp_path, status)
    result = subprocess.run(
        ["bash", str(DEPLOY / "nginx-check.sh"), str(http), str(snippet)],
        capture_output=True,
        text=True,
        env={"PATH": "/usr/bin:/bin", "NGINX": str(stub)},
    )
    return result, tmp_path / "capture"


def test_nginx_check_tests_the_snippet_inside_a_server_block(tmp_path: Path) -> None:
    result, capture = run_check(tmp_path, 0)
    assert result.returncode == 0, result.stderr
    args = (capture / "args").read_text().split()
    assert args[0] == "-t" and "-c" in args
    main = (capture / "main.conf").read_text()
    http_part = main[main.index("http {") :]
    assert f"include {tmp_path / 'http.conf'};" in http_part
    server = http_part[http_part.index("server {") :]
    assert f"include {tmp_path / 'snippet.conf'};" in server
    assert "events {" in main
    assert not brace_problems(main)


def test_nginx_check_fails_when_nginx_rejects_the_config(tmp_path: Path) -> None:
    result, _ = run_check(tmp_path, 1)
    assert result.returncode != 0


def test_setup_runs_the_snippet_check_before_installing_nginx_files() -> None:
    text = (DEPLOY / "setup-vps.sh").read_text()
    check = text.index("nginx-check.sh")
    install = text.index('render "${DEPLOY}/nginx-location.conf" /etc/nginx/snippets/lcp-sync.conf')
    assert check < install


def test_setup_documents_a_dedicated_socket_group() -> None:
    text = (DEPLOY / "setup-vps.sh").read_text()
    assert "LCP_SYNC_NGINX_GROUP" in text
    assert re.search(r"groupadd .*lcpsync-proxy", text)
    design = (DEPLOY.parents[1] / "docs" / "sync-design.md").read_text()
    assert "no other local process" not in design


def _block(text: str, opener: str) -> str:
    """The lines of the block whose first line is `opener`, through its closing brace (quoted braces ignored)."""
    lines = text.splitlines()
    start = next(index for index, line in enumerate(lines) if line.strip() == opener)
    depth = 0
    for index in range(start, len(lines)):
        code = unquoted(lines[index])
        depth += code.count("{") - code.count("}")
        if depth == 0:
            return "\n".join(lines[start : index + 1])
    raise AssertionError(f"unbalanced block {opener}")


def test_agent_location_has_the_sync_protections() -> None:
    text = (DEPLOY / "nginx-location.conf").read_text()
    agent = _block(text, "location ^~ /api/agent/v1/ {")
    assert not brace_problems(agent)
    for directive in (
        "client_max_body_size 1m;",
        "proxy_set_header X-Forwarded-For $remote_addr;",
        "access_log /var/log/nginx/lcp-sync.access.log lcp_sync;",
        "error_log /var/log/nginx/lcp-sync.error.log crit;",
        "proxy_pass http://lcp_sync;",
        "limit_req zone=lcp_agent_client",
    ):
        assert directive in agent, directive
    payloads = _block(agent, 'location ~ "^/api/agent/v1/grants/[0-9a-f]{32}/payloads/[0-9a-f]{64}$" {')
    assert "client_max_body_size 33m;" in payloads
    # 33 MiB appears only on sync blob uploads and agent share payload uploads.
    assert text.count("client_max_body_size 33m;") == 2
    outside = agent.replace(payloads, "")
    assert "33m" not in outside


def test_agent_rate_limit_never_keys_on_authorization() -> None:
    http = (DEPLOY / "nginx-http.conf").read_text()
    zone = next(line for line in http.splitlines() if "zone=lcp_agent_client" in line)
    assert zone.startswith("limit_req_zone $lcp_sync_client ")
    for path in DEPLOY.glob("*.conf"):
        code = "\n".join(unquoted(line) for line in path.read_text().splitlines())
        assert "http_authorization" not in code.lower(), path.name
        assert "add_header Access-Control" not in code, path.name


def test_setup_enforces_the_agent_share_directory() -> None:
    text = (DEPLOY / "setup-vps.sh").read_text()
    create = 'install -d -m 700 -o "${SERVICE_USER}" -g "${SERVICE_USER}" "${DATA_DIR}/agent-shares"'
    enforce = 'safe_dir_mode "${DATA_DIR}/agent-shares" "${SERVICE_USER}" "${SERVICE_USER}" 700 || exit 1'
    assert create in text and enforce in text
    # Enforced on every run, after init could have created it.
    assert text.rindex(enforce) > text.index('lcp-sync" init')


def test_setup_searches_nginx_through_symlinked_sites() -> None:
    # Debian and Ubuntu enable sites with symlinks, and `grep -r` skips symlinks it
    # meets while recursing; `grep -R` follows them.
    text = (DEPLOY / "setup-vps.sh").read_text()
    searches = [line for line in text.splitlines() if re.search(r"\bgrep\s+-\w*[rR]", line) and "/etc/nginx" in line]
    assert searches, "setup-vps.sh no longer searches /etc/nginx"
    for line in searches:
        assert re.search(r"\bgrep\s+-\w*R", line), line
