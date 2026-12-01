"""Per-grant audit without content, and app-level rate limits per agent token and per user."""

from agent_fixtures import AGENT, call_tool, fictional_student, rpc
from conftest import Harness

SENTINEL_QUERY = "quokka-sentinel-query"


def test_audit_rows_never_hold_query_text_or_content(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=False)
    grant = student.grants["xy"]
    call_tool(harness, grant, "search_transcripts", {"query": SENTINEL_QUERY})
    call_tool(harness, grant, "search_transcripts", {"query": "photosynthesis"})
    call_tool(harness, grant, "get_transcript", {"recording_id": student.lectures["x"].recording_id})
    rpc(harness, grant.token, "tools/call", {"name": "sentinel-tool-name-" + SENTINEL_QUERY})
    rpc(harness, grant.token, "resources/list")
    with harness.connect() as conn:
        columns = [row["name"] for row in conn.execute("PRAGMA table_info(agent_audit)")]
        rows = [dict(row) for row in conn.execute("SELECT * FROM agent_audit ORDER BY rowid")]
    assert set(columns) == {"user_id", "grant_id", "at", "tool", "outcome"}
    assert [(row["tool"], row["outcome"]) for row in rows] == [
        ("search_transcripts", "allowed"),
        ("search_transcripts", "allowed"),
        ("get_transcript", "allowed"),
        ("unknown_tool", "denied"),
        ("resources/list", "allowed"),
    ]
    text = repr(rows)
    for forbidden in (SENTINEL_QUERY, "photosynthesis", "Photosynthesis", "alpha", "sentinel-tool-name"):
        assert forbidden not in text


def test_rate_limit_per_token(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=True)
    limiter = harness.app.state.agent_limiter
    limiter.per_token, limiter.per_user = 3, 100
    x, y = student.grants["x"], student.grants["y"]
    for _ in range(3):
        assert rpc(harness, x.token, "ping").status_code == 200
    limited = rpc(harness, x.token, "ping")
    assert limited.status_code == 429 and limited.json() == {"error": "rate_limited"}
    assert int(limited.headers["Retry-After"]) >= 1
    # Another grant (token) of the same student has its own budget.
    assert rpc(harness, y.token, "ping").status_code == 200
    harness.clock.advance(61)
    assert rpc(harness, x.token, "ping").status_code == 200


def test_rate_limit_per_user_and_not_per_address(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=True)
    bob = fictional_student(harness, "fictional-bob", "bravo", two_grants=False)
    limiter = harness.app.state.agent_limiter
    limiter.per_token, limiter.per_user = 100, 4
    x, y = student.grants["x"], student.grants["y"]
    for token in (x.token, y.token, x.token, y.token):
        assert rpc(harness, token, "ping").status_code == 200
    assert rpc(harness, y.token, "ping").status_code == 429
    # Bob shares the same client address (a cloud provider) and is unaffected.
    assert rpc(harness, bob.grants["xy"].token, "ping").status_code == 200


def test_rate_limited_and_unauthenticated_calls_do_not_reach_tools(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=False)
    harness.app.state.agent_limiter.per_token = 1
    grant = student.grants["xy"]
    assert rpc(harness, grant.token, "ping").status_code == 200
    assert rpc(harness, grant.token, "tools/call", {"name": "list_classes"}).status_code == 429
    with harness.connect() as conn:
        assert conn.execute("SELECT COUNT(*) FROM agent_audit").fetchone()[0] == 0


def test_usage_endpoint_is_bounded(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=False)
    grant = student.grants["xy"]
    for _ in range(5):
        call_tool(harness, grant, "list_classes")
    response = harness.client.get(f"{AGENT}/grants/{grant.grant_id}/usage?limit=2", headers=student.account.headers)
    assert len(response.json()["usage"]) == 2
    assert harness.client.get(f"{AGENT}/grants/{grant.grant_id}/usage?limit=1000", headers=student.account.headers).status_code == 400


def test_gc_bounds_the_audit_per_grant(harness: Harness) -> None:
    from lcp_sync import ops
    from lcp_sync.agent_grants import AUDIT_RETENTION_SECONDS, AUDIT_ROWS_PER_GRANT

    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=True)
    x, y = student.grants["x"], student.grants["y"]
    now = int(harness.clock())
    with harness.connect() as conn:
        rows = [(student.account.user_id, x.grant_id, now - index, "list_classes", "allowed") for index in range(AUDIT_ROWS_PER_GRANT + 5)]
        rows.append((student.account.user_id, y.grant_id, now - AUDIT_RETENTION_SECONDS - 1, "list_classes", "allowed"))
        rows.append((student.account.user_id, y.grant_id, now, "list_classes", "allowed"))
        conn.executemany("INSERT INTO agent_audit (user_id, grant_id, at, tool, outcome) VALUES (?, ?, ?, ?, ?)", rows)
        ops.gc(conn, harness.config, now=now)
        counts = dict(conn.execute("SELECT grant_id, COUNT(*) FROM agent_audit GROUP BY grant_id").fetchall())
        newest = conn.execute("SELECT MAX(at) FROM agent_audit WHERE grant_id = ?", (x.grant_id,)).fetchone()[0]
    assert counts == {x.grant_id: AUDIT_ROWS_PER_GRANT, y.grant_id: 1}
    assert newest == now
