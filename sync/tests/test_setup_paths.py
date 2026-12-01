"""setup-vps.sh path rules, exercised through the sourced check-paths.sh (nothing is installed)."""

import getpass
import re
import secrets
import shutil
import subprocess
from pathlib import Path

import pytest

DEPLOY = Path(__file__).resolve().parents[1] / "deploy"
ME = getpass.getuser()


@pytest.fixture
def plain_tmp():
    """A temp directory whose path matches ^/[A-Za-z0-9._/-]+$ (pytest's tmp_path has underscores)."""
    path = Path("/tmp") / f"lcps-{secrets.token_hex(6)}"
    path.mkdir()
    try:
        yield path
    finally:
        shutil.rmtree(path, ignore_errors=True)


def check(function: str, *args: str) -> subprocess.CompletedProcess:
    script = f'. "{DEPLOY / "check-paths.sh"}"; {function} "$@"'
    return subprocess.run(["bash", "-c", script, "check", *args], capture_output=True, text=True)


GROUP = subprocess.run(["id", "-gn"], capture_output=True, text=True).stdout.strip()


@pytest.mark.parametrize(
    "path",
    ["/", "/srv", "/var", "/var/www", "/home", "/tmp", "/etc", "/opt", "/usr", "/srv/", "/var/www/"],
)
def test_data_dir_denies_system_directories(path: str) -> None:
    result = check("check_data_dir", path, ME)
    assert result.returncode != 0
    assert result.stderr


@pytest.mark.parametrize(
    "path",
    [
        "/etc/nginx/lcp", "/etc/lcp-sync", "/usr/local/src", "/usr/local/lcp", "/home/someone/lcp", "/root/lcp",
        "/run/lcp-sync", "/run/x", "/tmp/lcp", "/var/tmp/lcp", "/proc/lcp", "/sys/lcp", "/dev/lcp", "/boot/lcp",
        "/opt/lcp-sync", "/opt/lcp-sync/data", "/root", "/proc", "/run",
    ],
)
def test_data_dir_denies_system_prefixes_and_everything_under_them(path: str) -> None:
    result = check("check_data_dir", path, ME)
    assert result.returncode != 0
    assert "refusing" in result.stderr


@pytest.mark.parametrize(
    "path",
    ["relative/data", "/data dir", "/data|x", "/data&x", "/srv/../etc", "/srv/./x", "//srv/x", "/data$HOME", "/da;ta", ""],
)
def test_data_dir_rejects_unsafe_syntax(path: str) -> None:
    assert check("check_data_dir", path, ME).returncode != 0


def test_data_dir_accepts_a_new_path_outside_the_deny_list() -> None:
    assert check("check_data_dir", f"/srv/lcp-sync-fictional-{secrets.token_hex(4)}/data", ME).returncode == 0
    assert check("check_data_dir", "/lcp-sync-fictional-new-path", ME).returncode == 0


def test_existing_directories_must_already_belong_to_the_service_user(plain_tmp: Path) -> None:
    empty = plain_tmp / "empty"
    empty.mkdir()
    result = check("check_owned_dir", str(empty), "nobody")
    assert result.returncode != 0 and "not owned by nobody" in result.stderr
    assert check("check_owned_dir", str(empty), ME).returncode == 0
    link = plain_tmp / "link"
    link.symlink_to(empty)
    assert check("check_owned_dir", str(link), ME).returncode != 0
    target = plain_tmp / "file"
    target.write_text("x")
    assert check("check_owned_dir", str(target), ME).returncode != 0


def test_existing_system_directory_is_refused_even_if_empty() -> None:
    candidates = [Path(p) for p in ("/var/mail", "/var/lib", "/var/cache", "/var/db")]
    existing = next(p for p in candidates if p.is_dir() and not p.is_symlink() and p.owner() != ME)
    result = check("check_data_dir", str(existing), ME)
    assert result.returncode != 0


def test_data_dir_directly_under_root_must_be_new() -> None:
    existing = next(path for path in Path("/").iterdir() if path.is_dir() and re.fullmatch(r"[A-Za-z0-9._-]+", path.name))
    assert check("check_data_dir", str(existing), ME).returncode != 0


def test_resolve_path_follows_symlinks_for_new_paths(plain_tmp: Path) -> None:
    (plain_tmp / "evil").symlink_to("/usr")
    resolved = check("resolve_path", str(plain_tmp / "evil" / "lcp-data")).stdout.strip()
    assert resolved == str(Path("/usr").resolve() / "lcp-data")
    assert check("check_denied_prefix", resolved).returncode != 0
    real = plain_tmp.resolve()
    assert check("resolve_path", str(plain_tmp / "a" / "b")).stdout.strip() == str(real / "a" / "b")


def test_safe_dir_mode_rechecks_before_changing(plain_tmp: Path) -> None:
    owned = plain_tmp / "owned"
    owned.mkdir()
    assert check("safe_dir_mode", str(owned), ME, GROUP, "710").returncode == 0
    assert (owned.stat().st_mode & 0o777) == 0o710
    link = plain_tmp / "link"
    link.symlink_to(owned)
    assert check("safe_dir_mode", str(link), ME, GROUP, "700").returncode != 0
    assert check("safe_dir_mode", str(owned), "nobody", GROUP, "700").returncode != 0
    assert (owned.stat().st_mode & 0o777) == 0o710


def test_setup_rechecks_before_every_chown_and_chmod() -> None:
    text = (DEPLOY / "setup-vps.sh").read_text()
    for line in text.splitlines():
        code = line.strip()
        if code.startswith(("chown", "chmod")) and "PREFIX" not in code:
            raise AssertionError(f"unguarded {code}")
    assert "safe_dir_mode" in text


def test_checkout_uses_the_same_path_rule(plain_tmp: Path) -> None:
    tmp_path = plain_tmp
    (tmp_path / "sync" / "lcp_sync").mkdir(parents=True)
    (tmp_path / "sync" / "requirements.lock").write_text("")
    assert check("check_checkout", str(tmp_path)).returncode == 0
    for bad in ("/srv", "/", str(tmp_path) + "/../x", str(tmp_path / "with space"), str(tmp_path / "missing")):
        assert check("check_checkout", bad).returncode != 0


def test_setup_script_uses_the_checks_and_quotes_expansions() -> None:
    text = (DEPLOY / "setup-vps.sh").read_text()
    assert 'check_data_dir "${DATA_DIR}" "${SERVICE_USER}"' in text
    assert 'check_checkout "${CHECKOUT}"' in text
    unquoted = []
    heredoc_end = None
    for number, line in enumerate(text.splitlines(), 1):
        if heredoc_end is not None:
            if line.strip() == heredoc_end:
                heredoc_end = None
            continue
        opener = re.search(r"<<-?'?(\w+)'?", line)
        if opener:
            heredoc_end = opener.group(1)
        code = line.split(" #")[0]
        if code.lstrip().startswith("#") or "[[" in code:
            continue
        stripped = code
        while re.search(r"\$\([^()]*\)", stripped):  # collapse command substitutions first
            stripped = re.sub(r"\$\([^()]*\)", "CMD", stripped)
        stripped = re.sub(r'"(?:[^"\\]|\\.)*"', '""', stripped)
        stripped = re.sub(r"'[^']*'", "''", stripped)
        if re.search(r"\$\{?[A-Za-z_]", stripped):
            unquoted.append((number, line))
    assert unquoted == []
