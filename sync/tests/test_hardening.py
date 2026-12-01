"""Review fixes: sensitive-action backoff, bootstrap invite, per-/64 budget, socket trust,
reset-code invalidation, recovery after reset, per-user epochs and operator guards."""

import asyncio
import base64
import os
import re
import socket
import stat
import tempfile
from pathlib import Path

import pytest

from conftest import API, DAY, Harness, b64, new_library_id
from lcp_sync import cli, db, ops, store
from lcp_sync.app import ForwardedFromSocket
from lcp_sync.config import ConfigError, parse_config
from lcp_sync.throttle import PREFIX48_BUDGET, PREFIX_BUDGET, SENSITIVE_REVOKE_AFTER

DEPLOY = Path(__file__).resolve().parents[1] / "deploy"


def new_credentials() -> dict:
    return {
        "new_salt": b64(os.urandom(16)),
        "new_auth_key": b64(os.urandom(32)),
        "new_wrapped_key": b64(os.urandom(60)),
    }


def revoke_with(harness: Harness, account, key: bytes, device_id: str | None = None):
    return harness.client.post(
        f"{API}/devices/{device_id or account.device_id}/revoke", json={"auth_key": b64(key)}, headers=account.headers
    )


# 1. Sensitive actions are throttled per user ------------------------------------------


def test_sensitive_actions_back_off_per_user(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    other = harness.login(account).json()["device_id"]
    for _ in range(3):
        assert revoke_with(harness, account, os.urandom(32), other).status_code == 403
    throttled = revoke_with(harness, account, account.auth_key, other)
    assert throttled.status_code == 429
    assert int(throttled.headers["Retry-After"]) >= 1
    # The counter is shared by every sensitive endpoint for this user.
    delete = harness.client.post(
        f"{API}/account/delete", json={"auth_key": b64(account.auth_key), "username": account.username}, headers=account.headers
    )
    assert delete.status_code == 429
    # Ordinary token requests are never delayed.
    assert harness.client.get(f"{API}/devices", headers=account.headers).status_code == 200
    harness.clock.advance(int(throttled.headers["Retry-After"]))
    assert revoke_with(harness, account, account.auth_key, other).status_code == 204


def test_sensitive_success_clears_the_counter(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    other = harness.login(account).json()["device_id"]
    for _ in range(2):
        revoke_with(harness, account, os.urandom(32), other)
    library = new_library_id()
    harness.backup(account, library)
    url = f"{API}/libraries/{library}/generations/expire"
    ok = harness.client.post(url, json={"auth_key": b64(account.auth_key), "before_seq": 1}, headers=account.headers)
    assert ok.status_code == 200
    for _ in range(2):
        assert revoke_with(harness, account, os.urandom(32), other).status_code == 403
    assert revoke_with(harness, account, account.auth_key, other).status_code == 204


def test_repeated_sensitive_failures_revoke_the_calling_token(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    spare = harness.login(account).json()
    failures = 0
    while failures < SENSITIVE_REVOKE_AFTER:
        response = revoke_with(harness, account, os.urandom(32), spare["device_id"])
        if response.status_code == 429:
            harness.clock.advance(int(response.headers["Retry-After"]))
            continue
        assert response.status_code == 403
        failures += 1
    assert harness.client.get(f"{API}/devices", headers=account.headers).status_code == 401
    spare_headers = {"Authorization": f"Bearer {spare['token']}"}
    assert harness.client.get(f"{API}/devices", headers=spare_headers).status_code == 200


# 6. Bootstrap invite ----------------------------------------------------------------


def test_bootstrap_invite_allows_the_first_account_without_a_privacy_notice(tmp_path: Path) -> None:
    harness = Harness(tmp_path, privacy_url="")
    with harness.connect() as conn, pytest.raises(ops.OperatorError):
        ops.create_invite(conn, harness.config, now=harness.clock())
    code = harness.invite(bootstrap=True)
    with harness.connect() as conn:
        assert conn.execute("SELECT bootstrap FROM invites").fetchone()[0] == 1
    response = harness.client.post(f"{API}/auth/register", json=harness.register_body("fictional-operator", code))
    assert response.status_code == 201
    with harness.connect() as conn, pytest.raises(ops.OperatorError):
        ops.create_invite(conn, harness.config, now=harness.clock(), bootstrap=True)


def test_bootstrap_invite_is_void_once_any_account_exists(tmp_path: Path) -> None:
    harness = Harness(tmp_path, privacy_url="")
    first, second = harness.invite(bootstrap=True), harness.invite(bootstrap=True)
    assert harness.client.post(f"{API}/auth/register", json=harness.register_body("fictional-operator", first)).status_code == 201
    late = harness.client.post(f"{API}/auth/register", json=harness.register_body("fictional-late", second))
    assert late.status_code == 403


def test_cli_bootstrap_invite(tmp_path: Path, monkeypatch, capsys) -> None:
    harness = Harness(tmp_path, privacy_url="")
    config_path = tmp_path / "c.toml"
    config_path.write_text(f'data_dir = "{harness.config.data_dir}"\nsocket_path = "{tmp_path / "s.sock"}"\n')
    monkeypatch.setenv("LCP_SYNC_CONFIG", str(config_path))
    assert cli.main(["invite", "create"]) == 2
    assert cli.main(["invite", "create", "--bootstrap"]) == 0
    assert "Invite code: " in capsys.readouterr().out


# 7. Per-/64 hashing budget and the nginx map ------------------------------------------


def login_unknown(harness: Harness, client, index: int):
    return client.post(
        f"{API}/auth/login",
        json={"username": f"fictional-probe{index}", "auth_key": b64(os.urandom(32)), "device_name": "x"},
    )


def test_prefix_budget_limits_hashing_per_ipv6_64(harness: Harness, monkeypatch) -> None:
    calls = []
    original = harness.app.state.services.hasher.verify
    monkeypatch.setattr(harness.app.state.services.hasher, "verify", lambda *a, **k: calls.append(1) or original(*a, **k))
    for index in range(PREFIX_BUDGET):
        client = harness.new_client(host=f"2001:db8:1:2::{index + 1:x}")
        assert login_unknown(harness, client, index).status_code == 401
    assert len(calls) == PREFIX_BUDGET
    blocked = login_unknown(harness, harness.new_client(host="2001:db8:1:2:ffff::1"), 999)
    assert blocked.status_code == 429
    assert 1 <= int(blocked.headers["Retry-After"]) <= 60
    assert len(calls) == PREFIX_BUDGET, "the budget is checked before hashing"
    other = harness.new_client(host="2001:db8:1:3::1")
    assert login_unknown(harness, other, 1000).status_code == 401
    same = harness.new_client(host="2001:db8:1:2::77")
    assert harness.client.post(f"{API}/auth/register", json=harness.register_body("fictional-x")).status_code == 201
    assert same.post(f"{API}/auth/register", json=harness.register_body("fictional-y")).status_code == 429
    assert same.post(f"{API}/auth/reset", json={"reset_code": "x" * 22, **new_credentials()}).status_code == 429
    harness.clock.advance(60)
    assert login_unknown(harness, same, 1001).status_code == 401


def nginx_map_rules() -> list[tuple[re.Pattern, str]]:
    text = (DEPLOY / "nginx-http.conf").read_text()
    block = re.search(r"map \$remote_addr \$lcp_sync_client \{(.*?)\n\}", text, re.S).group(1)
    rules = []
    for line in block.splitlines():
        line = line.split("#")[0].strip().rstrip(";")
        if line.startswith('"~'):
            pattern, value = re.match(r'"~(.*)"\s+(\S+)', line).groups()
            rules.append((re.compile(pattern.replace("(?<", "(?P<")), value))
    return rules


def nginx_key(address: str) -> str:
    for pattern, value in nginx_map_rules():
        match = pattern.search(address)
        if match:
            return match.expand(re.sub(r"\$(\w+)", r"\\g<\1>", value))
    return address


def test_nginx_auth_zone_keys_ipv6_by_64() -> None:
    http = (DEPLOY / "nginx-http.conf").read_text()
    assert re.search(r"limit_req_zone \$lcp_sync_client zone=lcp_sync_auth", http)
    assert nginx_key("2001:db8:1:2:aaaa:bbbb:cccc:dddd") == nginx_key("2001:db8:1:2:1:2:3:4")
    assert nginx_key("2001:db8:1:2::5") == nginx_key("2001:db8:1:2:5:6:7:8")
    assert nginx_key("2001:db8:1:2::5") != nginx_key("2001:db8:1:3::5")
    assert nginx_key("2001:db8::1") == nginx_key("2001:db8::abcd")
    assert nginx_key("198.51.100.7") == "198.51.100.7"
    assert nginx_key("::ffff:198.51.100.7") == "198.51.100.7"


# 8. Unix socket and forwarded-header trust ---------------------------------------------


def run_forwarded(scope_client, forwarded: str | None) -> object:
    seen = {}

    async def app(scope, receive, send):
        seen["client"] = scope.get("client")

    headers = [(b"x-forwarded-for", forwarded.encode())] if forwarded is not None else []
    scope = {"type": "http", "client": scope_client, "headers": headers}
    asyncio.run(ForwardedFromSocket(app)(scope, None, None))
    return seen["client"]


def test_forwarded_for_is_trusted_only_from_the_unix_socket() -> None:
    assert run_forwarded(None, "203.0.113.9") == ("203.0.113.9", 0)
    assert run_forwarded(None, "2001:db8::1") == ("2001:db8::1", 0)
    assert run_forwarded(("127.0.0.1", 5000), "203.0.113.9") == ("127.0.0.1", 5000)
    assert run_forwarded(None, "not-an-address") is None
    assert run_forwarded(None, None) is None


def test_config_allows_only_loopback_tcp_and_defaults_to_a_socket(tmp_path: Path) -> None:
    data = str(tmp_path / "data")
    config = parse_config({"data_dir": data})
    assert config.port is None
    assert config.socket_path == Path("/run/lcp-sync/sync.sock")
    for host in ("127.0.0.1", "::1"):
        assert parse_config({"data_dir": data, "host": host, "port": 8199}).host == host
    for host in ("0.0.0.0", "::", "198.51.100.7"):
        with pytest.raises(ConfigError):
            parse_config({"data_dir": data, "host": host, "port": 8199})
    with pytest.raises(ConfigError):
        parse_config({"data_dir": data, "socket_path": "relative.sock"})


def test_listen_target_prefers_systemd_socket_then_tcp_then_path(tmp_path: Path) -> None:
    data = str(tmp_path / "data")
    socket_config = parse_config({"data_dir": data, "socket_path": str(tmp_path / "s.sock")})
    tcp_config = parse_config({"data_dir": data, "port": 8199})
    pid = os.getpid()
    assert cli.listen_target(socket_config, {"LISTEN_FDS": "1", "LISTEN_PID": str(pid)}, pid) == {"fd": 3}
    assert cli.listen_target(socket_config, {"LISTEN_FDS": "1", "LISTEN_PID": "1"}, pid) == {"uds": tmp_path / "s.sock"}
    assert cli.listen_target(tcp_config, {}, pid) == {"host": "127.0.0.1", "port": 8199}


def test_bound_socket_is_group_only() -> None:
    directory = Path(tempfile.mkdtemp(prefix="lcps"))
    try:
        path = directory / "s.sock"
        sock = cli.bind_unix_socket(path)
        try:
            assert stat.S_ISSOCK(path.stat().st_mode)
            assert stat.S_IMODE(path.stat().st_mode) == 0o660
            assert sock.family == socket.AF_UNIX
        finally:
            sock.close()
    finally:
        for child in directory.iterdir():
            child.unlink()
        directory.rmdir()


def test_deploy_files_use_the_socket() -> None:
    http = (DEPLOY / "nginx-http.conf").read_text()
    location = (DEPLOY / "nginx-location.conf").read_text()
    unit = (DEPLOY / "lcp-sync.socket").read_text()
    assert re.search(r"upstream lcp_sync \{\s*server unix:@SOCKET@;", http)
    assert "127.0.0.1" not in location and "@PORT@" not in location
    assert location.count("proxy_pass http://lcp_sync;") == 3
    assert "SocketMode=0660" in unit and "SocketGroup=@NGINX_GROUP@" in unit and "ListenStream=@SOCKET@" in unit
    service = (DEPLOY / "lcp-sync.service").read_text()
    assert "Requires=lcp-sync.socket" in service


# 9. Reset codes are invalidated -------------------------------------------------------


def reset_code(harness: Harness, username: str) -> str:
    with harness.connect() as conn:
        code = ops.create_reset(conn, username, "fictional check", now=harness.clock())
    harness.remember(code)
    return code


def test_a_new_reset_code_voids_older_ones(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    first = reset_code(harness, account.username)
    second = reset_code(harness, account.username)
    assert harness.client.post(f"{API}/auth/reset", json={"reset_code": first, **new_credentials()}).status_code == 403
    assert harness.client.post(f"{API}/auth/reset", json={"reset_code": second, **new_credentials()}).status_code == 200


def test_password_change_voids_open_reset_codes(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    code = reset_code(harness, account.username)
    body = {"current_auth_key": b64(account.auth_key), **new_credentials()}
    assert harness.client.post(f"{API}/account/password", json=body, headers=account.headers).status_code == 200
    assert harness.client.post(f"{API}/auth/reset", json={"reset_code": code, **new_credentials()}).status_code == 403


def test_completing_a_reset_voids_the_users_other_codes(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    code = reset_code(harness, account.username)
    stray = "fictional-stray-code-value"
    with harness.connect() as conn:
        conn.execute(
            "INSERT INTO reset_codes (user_id, code_hash, identity_check, created_at, expires_at) VALUES (?, ?, 'x', ?, ?)",
            (account.user_id, ops.code_hash(stray), harness.clock(), harness.clock() + 3600),
        )
    assert harness.client.post(f"{API}/auth/reset", json={"reset_code": code, **new_credentials()}).status_code == 200
    with harness.connect() as conn:
        assert conn.execute("SELECT COUNT(*) FROM reset_codes WHERE used_at IS NULL").fetchone()[0] == 0


# Recovery after reset -------------------------------------------------------------


def test_reset_without_a_new_wrap_keeps_the_stored_wrap_for_recovery(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    code = reset_code(harness, account.username)
    credentials = new_credentials()
    del credentials["new_wrapped_key"]
    response = harness.client.post(f"{API}/auth/reset", json={"reset_code": code, **credentials})
    assert response.status_code == 200
    data = response.json()
    assert data["user_id"] == account.user_id
    assert base64.b64decode(data["wrapped_key"]) == account.wrapped_key
    assert base64.b64decode(data["recovery_wrapped_key"]) == account.recovery_wrapped_key
    # The Mac unwraps the data key with the recovery secret and installs a new password wrap.
    new_wrap = os.urandom(60)
    change = harness.client.post(
        f"{API}/account/password",
        json={
            "current_auth_key": credentials["new_auth_key"],
            "new_salt": b64(os.urandom(16)),
            "new_auth_key": b64(os.urandom(32)),
            "new_wrapped_key": b64(new_wrap),
        },
        headers={"Authorization": f"Bearer {data['token']}"},
    )
    assert change.status_code == 200
    assert base64.b64decode(change.json()["wrapped_key"]) == new_wrap


def test_cli_never_prints_a_wrap(harness: Harness, tmp_path: Path, monkeypatch, capsys) -> None:
    account = harness.register("fictional-ada")
    config_path = tmp_path / "c.toml"
    config_path.write_text(
        f'data_dir = "{harness.config.data_dir}"\nprivacy_notice_url = "https://privacy.example.invalid/n"\n'
    )
    monkeypatch.setenv("LCP_SYNC_CONFIG", str(config_path))
    for argv in (["reset", "create", account.username, "--identity-check", "x"], ["stats"], ["invite", "create"]):
        assert cli.main(argv) == 0
    out = capsys.readouterr().out
    for value in (account.wrapped_key, account.recovery_wrapped_key, account.salt):
        assert b64(value) not in out


# Low: per-user epoch, operator guards ----------------------------------------------------


def login_epoch(harness: Harness, account) -> str:
    return harness.login(account).json()["server_epoch"]


def test_import_rotates_only_that_users_epoch(harness: Harness, tmp_path: Path) -> None:
    alice = harness.register("fictional-alice")
    bob = harness.register("fictional-bob")
    harness.backup(alice, new_library_id())
    alice_before, bob_before = login_epoch(harness, alice), login_epoch(harness, bob)
    with harness.connect() as conn:
        server_before = db.server_epoch(conn)
        ops.export_user(conn, harness.config, alice.username, tmp_path / "a.tar")
        ops.import_user(conn, harness.config, tmp_path / "a.tar", replace=True)
        assert db.server_epoch(conn) == server_before
    alice_after = login_epoch(harness, alice)
    assert alice_after != alice_before and alice_after > server_before
    assert login_epoch(harness, bob) == bob_before
    with harness.connect() as conn:
        db.rotate_epoch(conn)
    assert login_epoch(harness, bob) != bob_before
    assert login_epoch(harness, alice) != alice_after


def test_cli_refuses_to_run_as_a_user_who_does_not_own_the_data_dir(harness: Harness, tmp_path: Path, monkeypatch, capsys) -> None:
    config_path = tmp_path / "c.toml"
    config_path.write_text(f'data_dir = "{harness.config.data_dir}"\n')
    monkeypatch.setenv("LCP_SYNC_CONFIG", str(config_path))
    monkeypatch.setattr(os, "geteuid", lambda: harness.config.data_dir.stat().st_uid + 1)
    assert cli.main(["stats"]) == 2
    assert "owner" in capsys.readouterr().err


def test_reset_completion_is_refused_for_codes_of_purged_accounts(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    code = reset_code(harness, account.username)
    harness.client.post(
        f"{API}/account/delete", json={"auth_key": b64(account.auth_key), "username": account.username}, headers=account.headers
    )
    with harness.connect() as conn:
        ops.purge_due(conn, harness.config, now=harness.clock() + 8 * DAY)
    assert harness.client.post(f"{API}/auth/reset", json={"reset_code": code, **new_credentials()}).status_code == 403


def test_store_reports_its_own_missing_ids(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    with harness.connect() as conn, pytest.raises(store.MissingBlobs) as raised:
        store.UserStore(conn, account.user_id).add_generation(new_library_id(), "a" * 64, ["a" * 64], 0, 0)
    assert raised.value.missing == ["a" * 64]


# Round 3: per-account cap across prefixes, /48 budget, reserved slot, bootstrap voiding ----


def test_login_failures_are_capped_per_username_across_addresses(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    statuses = []
    for index in range(8):
        client = harness.new_client(host=f"203.0.113.{index + 1}")
        statuses.append(harness.login(account, auth_key=os.urandom(32), client=client).status_code)
    assert statuses[:3] == [401, 401, 401]
    assert 429 in statuses[3:]
    fresh = harness.new_client(host="192.0.2.200")
    blocked = harness.login(account, client=fresh)
    assert blocked.status_code == 429
    assert 1 <= int(blocked.headers["Retry-After"]) <= 60


def test_a_login_marker_lets_the_student_past_an_attack_on_their_username(harness: Harness) -> None:
    alice = harness.register("fictional-ada")
    bob = harness.register("fictional-bo")
    for index in range(6):
        harness.login(alice, auth_key=os.urandom(32), client=harness.new_client(host=f"203.0.113.{index + 1}"))
    home = harness.new_client(host="192.0.2.10")
    assert harness.login(alice, client=home).status_code == 429
    assert harness.login(alice, client=home, marker=bob.login_marker).status_code == 429
    assert harness.login(alice, client=home, marker="lcpm_forged").status_code == 429
    trusted = harness.login(alice, client=home, marker=alice.login_marker)
    assert trusted.status_code == 200
    data = trusted.json()
    assert data["login_marker"] and data["login_marker"] != alice.login_marker
    harness.remember(data["login_marker"], data["token"])


def test_ipv6_48_budget_spans_its_64s(harness: Harness) -> None:
    statuses = []
    for index in range(PREFIX48_BUDGET + 1):
        client = harness.new_client(host=f"2001:db8:7:{index:x}::1")
        statuses.append(login_unknown(harness, client, index).status_code)
    assert statuses[:PREFIX48_BUDGET] == [401] * PREFIX48_BUDGET
    assert statuses[-1] == 429
    assert login_unknown(harness, harness.new_client(host="2001:db8:8::1"), 9999).status_code == 401


def test_one_hashing_slot_is_reserved_for_returning_devices(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    hasher = harness.app.state.services.hasher
    assert hasher.general.acquire(blocking=False)
    try:
        assert harness.login(account).status_code == 429
        assert harness.client.post(f"{API}/auth/register", json=harness.register_body("fictional-new")).status_code == 429
        assert harness.login(account, marker=account.login_marker).status_code == 200
        assert hasher.reserved.acquire(blocking=False)
        try:
            assert harness.login(account, marker=account.login_marker).status_code == 429
        finally:
            hasher.reserved.release()
    finally:
        hasher.general.release()


def test_a_successful_bootstrap_voids_other_bootstrap_invites(tmp_path: Path) -> None:
    harness = Harness(tmp_path, privacy_url="")
    first, second, third = (harness.invite(bootstrap=True) for _ in range(3))
    assert harness.client.post(f"{API}/auth/register", json=harness.register_body("fictional-operator", first)).status_code == 201
    with harness.connect() as conn:
        assert conn.execute("SELECT COUNT(*) FROM invites WHERE bootstrap = 1 AND used_at IS NULL").fetchone()[0] == 0
