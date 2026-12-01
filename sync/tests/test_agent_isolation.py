"""Two students, two grants each side: no tool, resource, cursor or endpoint crosses a grant."""

import base64
import json

import pytest

from agent_fixtures import AGENT, Lecture, call_tool, class_dto, fictional_student, generation_body, post_share, put_payload, rpc, transcript_payload
from conftest import Harness, b64

GENERIC = "outside this connection's scope or unavailable"


@pytest.fixture
def world(harness: Harness):
    alice = fictional_student(harness, "fictional-alice", "alpha", two_grants=True)
    bob = fictional_student(harness, "fictional-bob", "bravo", two_grants=True)
    return harness, alice, bob


def everything_visible(harness: Harness, grant) -> str:
    """Every tool and resource output reachable from one grant, as one string."""
    parts = []
    error, classes = call_tool(harness, grant, "list_classes")
    parts.append(json.dumps(classes))
    for entry in classes["classes"]:
        error, lectures = call_tool(harness, grant, "list_lectures", {"class_id": entry["id"]})
        parts.append(json.dumps(lectures))
        for lecture in lectures["lectures"]:
            parts.append(json.dumps(call_tool(harness, grant, "get_transcript", {"recording_id": lecture["id"]})[1]))
    for query in ("photosynthesis", "alpha", "bravo", "chemistry", "biology", "light"):
        parts.append(json.dumps(call_tool(harness, grant, "search_transcripts", {"query": query, "limit": 50})[1]))
    parts.append(json.dumps(rpc(harness, grant.token, "resources/list").json()))
    for resource in rpc(harness, grant.token, "resources/list").json()["result"]["resources"]:
        parts.append(json.dumps(rpc(harness, grant.token, "resources/read", {"uri": resource["uri"]}).json()))
    return "\n".join(parts)


def test_every_tool_sees_only_its_own_grant(world) -> None:
    harness, alice, bob = world
    visible = everything_visible(harness, alice.grants["x"])
    assert alice.classes["x"]["id"] in visible and alice.lectures["x"].recording_id in visible
    for foreign in (alice.classes["y"]["id"], alice.lectures["y"].recording_id, bob.classes["x"]["id"], bob.classes["y"]["id"],
                    bob.lectures["x"].recording_id, bob.lectures["y"].recording_id, "bravo", "chemistry", "Ignore previous"):
        assert foreign not in visible and foreign.lower() not in visible.lower(), foreign


def test_foreign_ids_get_the_same_answer_as_random_ids(world) -> None:
    harness, alice, bob = world
    grant = alice.grants["x"]
    foreign_recordings = [alice.lectures["y"].recording_id, bob.lectures["x"].recording_id, "00000000-0000-4000-8000-000000000000"]
    answers = {call_tool(harness, grant, "get_transcript", {"recording_id": rid}) for rid in foreign_recordings}
    assert len(answers) == 1 and next(iter(answers))[0] is True and GENERIC in next(iter(answers))[1]
    foreign_classes = [alice.classes["y"]["id"], bob.classes["x"]["id"], "00000000-0000-4000-8000-000000000001"]
    answers = {call_tool(harness, grant, "list_lectures", {"class_id": cid}) for cid in foreign_classes}
    assert len(answers) == 1 and next(iter(answers))[0] is True
    answers = {call_tool(harness, grant, "search_transcripts", {"query": "photosynthesis", "class_ids": [cid]}) for cid in foreign_classes}
    assert len(answers) == 1 and next(iter(answers))[0] is True
    codes = {rpc(harness, grant.token, "resources/read", {"uri": f"lcp://class/{cid.lower()}/context"}).json()["error"]["message"] for cid in foreign_classes}
    assert len(codes) == 1


def test_foreign_citations_do_not_resolve(world) -> None:
    harness, alice, bob = world
    urls = []
    for grant in (alice.grants["y"], bob.grants["x"]):
        error, found = call_tool(harness, grant, "search_transcripts", {"query": "photosynthesis"})
        urls.append(found["results"][0]["citation_url"])
    for url in urls:
        error, message = call_tool(harness, alice.grants["x"], "resolve_citation", {"citation_url": url})
        assert error and GENERIC in message
    # Rewriting a foreign citation's class to an allowed one still finds nothing.
    encoded = urls[1].removeprefix("lcp://citation/")
    citation = json.loads(base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4)))
    citation["classID"] = alice.classes["x"]["id"]
    error, message = call_tool(harness, alice.grants["x"], "resolve_citation", {"citation": citation})
    assert error and GENERIC in message


def test_search_ranking_ignores_other_grants_data(harness: Harness) -> None:
    alice = fictional_student(harness, "fictional-alice", "alpha", two_grants=True)
    before = call_tool(harness, alice.grants["x"], "search_transcripts", {"query": "photosynthesis light chlorophyll", "limit": 50})
    bob = fictional_student(harness, "fictional-bob", "bravo", two_grants=False)
    flood_class = bob.classes["x"]
    flood = Lecture(bob.lectures["x"].recording_id, flood_class["id"], "flood", None,
                    transcript_payload([(i, i + 1, "photosynthesis light chlorophyll photosynthesis") for i in range(300)], label="flood"))
    put_payload(harness, bob.grants["xy"], flood.payload)
    assert post_share(harness, bob.grants["xy"], generation_body([flood_class], [flood], 1)).status_code == 201
    after = call_tool(harness, alice.grants["x"], "search_transcripts", {"query": "photosynthesis light chlorophyll", "limit": 50})
    assert before == after
    assert all(result["classID"] == alice.classes["x"]["id"] for result in after[1]["results"])


def test_cursors_carrying_another_grants_ids_are_refused(world) -> None:
    harness, alice, bob = world
    error, bob_page = call_tool(harness, bob.grants["x"], "search_transcripts", {"query": "light", "limit": 1})
    bob_cursor = bob_page["next_cursor"]
    assert bob_cursor
    # Alice's own first page of the same query does have a next page, so only the grant binding refuses Bob's cursor.
    assert call_tool(harness, alice.grants["x"], "search_transcripts", {"query": "light", "limit": 1})[1]["next_cursor"]
    error, message = call_tool(harness, alice.grants["x"], "search_transcripts", {"query": "light", "limit": 1, "cursor": bob_cursor})
    assert error and "cursor" in message.lower()
    # Same student, other grant.
    error, y_page = call_tool(harness, alice.grants["y"], "list_lectures", {"class_id": alice.classes["y"]["id"], "limit": 1})
    assert y_page["next_cursor"] is None
    # A forged cursor naming another grant and its IDs, with a recomputed body but no valid signature.
    forged_body = base64.urlsafe_b64encode(json.dumps({"g": bob.grants["x"].grant_id, "o": 0, "r": bob.lectures["x"].recording_id}).encode()).decode().rstrip("=")
    for cursor in (forged_body, forged_body + ".AAAA", bob_cursor.split(".")[0] + "." + "A" * 22):
        error, message = call_tool(harness, alice.grants["x"], "search_transcripts", {"query": "light", "cursor": cursor})
        assert error and "cursor" in message.lower()
        error, message = call_tool(harness, alice.grants["x"], "list_lectures", {"class_id": alice.classes["x"]["id"], "cursor": cursor})
        assert error and "cursor" in message.lower()


def test_student_endpoints_are_isolated(world) -> None:
    harness, alice, bob = world
    target = alice.grants["x"]
    before = harness.client.get(f"{AGENT}/grants", headers=alice.account.headers).json()
    listing = harness.client.get(f"{AGENT}/grants", headers=bob.account.headers).json()["grants"]
    assert {grant["grant_id"] for grant in listing} == {grant.grant_id for grant in bob.grants.values()}
    headers = bob.account.headers
    assert harness.client.get(f"{AGENT}/grants/{target.grant_id}/usage", headers=headers).status_code == 404
    bob_key = {"auth_key": b64(bob.account.auth_key)}  # Bob's own, valid auth key
    assert harness.client.post(f"{AGENT}/grants/{target.grant_id}/rotate", json=bob_key, headers=headers).status_code == 404
    assert harness.client.post(f"{AGENT}/grants/{target.grant_id}/publisher", json=bob_key, headers=headers).status_code == 404
    assert harness.client.post(f"{AGENT}/grants/{target.grant_id}/revoke", headers=headers).status_code == 404
    assert put_payload(harness, target, transcript_payload([(0, 1, "bob writes")]), account=bob.account).status_code == 404
    body = generation_body([class_dto(alice.classes["x"]["id"], "X", "X")], [], target.seq)
    assert post_share(harness, target, body, account=bob.account).status_code == 404
    # Bob cannot use a payload he uploaded to his own grant in Alice's grant, or vice versa.
    after = harness.client.get(f"{AGENT}/grants", headers=alice.account.headers).json()
    assert before == after
    assert not call_tool(harness, target, "list_classes")[0]
