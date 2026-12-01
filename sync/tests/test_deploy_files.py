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
