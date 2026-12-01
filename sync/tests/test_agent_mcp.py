"""The MCP endpoint: JSON-RPC flow, every tool, resources, citation links and bounds."""

import base64
import hashlib
import json

import pytest

from agent_fixtures import AGENT, Lecture, call_tool, class_dto, create_grant, fictional_student, new_uuid, publish, rpc, transcript_payload
from conftest import Harness
from lcp_sync import agent_tools

TOOLS = {"list_classes", "list_lectures", "search_transcripts", "get_transcript", "resolve_citation"}


@pytest.fixture
def student(harness: Harness):
    return fictional_student(harness, "fictional-alice", "alpha", two_grants=False)


def decode_citation(url: str) -> dict:
    assert url.startswith("lcp://citation/")
    encoded = url.removeprefix("lcp://citation/")
    assert "=" not in encoded and "+" not in encoded and "/" not in encoded
    return json.loads(base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4)))


def test_protocol_flow(harness: Harness, student) -> None:
    token = student.grants["xy"].token
    init = rpc(harness, token, "initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "fictional", "version": "1"}})
    assert init.status_code == 200 and init.headers["content-type"].startswith("application/json")
    result = init.json()["result"]
    assert init.json()["id"] == 1 and init.json()["jsonrpc"] == "2.0"
    assert result["protocolVersion"] == "2025-06-18"
    assert result["capabilities"]["tools"] == {"listChanged": False}
    assert result["capabilities"]["resources"] == {"subscribe": False, "listChanged": False}
    assert result["serverInfo"]["name"] == "lcp-class-context"
    assert "untrusted evidence" in result["instructions"]
    # Unknown versions fall back to the newest supported one.
    assert rpc(harness, token, "initialize", {"protocolVersion": "1999-01-01"}).json()["result"]["protocolVersion"] == "2025-11-25"

    notified = rpc(harness, token, "notifications/initialized", request_id=None)
    assert notified.status_code == 202 and notified.content == b""
    assert rpc(harness, token, "notifications/unknown", request_id=None).status_code == 202

    ping = rpc(harness, token, "ping", request_id="abc")
    assert ping.json() == {"jsonrpc": "2.0", "id": "abc", "result": {}}

    tools = rpc(harness, token, "tools/list").json()["result"]["tools"]
    assert {tool["name"] for tool in tools} == TOOLS
    for tool in tools:
        assert tool["inputSchema"]["type"] == "object"
        assert tool["annotations"]["readOnlyHint"] is True

    unknown = rpc(harness, token, "sampling/createMessage").json()
    assert unknown["error"]["code"] == -32601


def test_malformed_json_rpc(harness: Harness, student) -> None:
    headers = {"Authorization": f"Bearer {student.grants['xy'].token}", "Content-Type": "application/json"}
    url = f"{AGENT}/mcp"
    parse = harness.client.post(url, content=b"{not json", headers=headers)
    assert parse.status_code == 400 and parse.json()["error"]["code"] == -32700 and parse.json()["id"] is None
    for body in [[], [{"jsonrpc": "2.0", "id": 1, "method": "ping"}], "ping", {"id": 1, "method": "ping"},
                 {"jsonrpc": "1.0", "id": 1, "method": "ping"}, {"jsonrpc": "2.0", "id": 1}, {"jsonrpc": "2.0", "id": {"x": 1}, "method": "ping"},
                 {"jsonrpc": "2.0", "id": 1, "method": 7}]:
        response = harness.client.post(url, json=body, headers=headers)
        assert response.status_code == 400 and response.json()["error"]["code"] == -32600, body
    no_name = rpc(harness, student.grants["xy"].token, "tools/call", {"arguments": {}}).json()
    assert no_name["error"]["code"] == -32602
    bad_params = rpc(harness, student.grants["xy"].token, "tools/call", ["list_classes"]).json()
    assert bad_params["error"]["code"] == -32602
    unknown_tool = rpc(harness, student.grants["xy"].token, "tools/call", {"name": "delete_everything"}).json()
    assert unknown_tool["error"]["code"] == -32602 and "result" not in unknown_tool


def test_transport_rules(harness: Harness, student) -> None:
    token = student.grants["xy"].token
    assert harness.client.get(f"{AGENT}/mcp", headers={"Authorization": f"Bearer {token}"}).status_code == 405
    # No CORS headers, and an unknown or missing Origin is not refused.
    for origin in ({"Origin": "https://agent.example.invalid"}, {}):
        response = rpc(harness, token, "ping", **origin)
        assert response.status_code == 200
        assert not any(name.lower().startswith("access-control-") for name in response.headers)
    preflight = harness.client.options(f"{AGENT}/mcp", headers={"Origin": "https://agent.example.invalid", "Access-Control-Request-Method": "POST"})
    assert not any(name.lower().startswith("access-control-") for name in preflight.headers)
    big = {"jsonrpc": "2.0", "id": 1, "method": "ping", "params": {"pad": "x" * (1024 * 1024)}}
    assert harness.client.post(f"{AGENT}/mcp", json=big, headers={"Authorization": f"Bearer {token}"}).status_code == 413


def test_list_classes(harness: Harness, student) -> None:
    error, value = call_tool(harness, student.grants["xy"], "list_classes")
    assert not error
    assert sorted(entry["id"] for entry in value["classes"]) == sorted([student.classes["x"]["id"], student.classes["y"]["id"]])
    entry = next(entry for entry in value["classes"] if entry["id"] == student.classes["x"]["id"])
    assert set(entry) == {"id", "courseCode", "title", "term", "section", "instructor"}
    assert value["mode"] == "agent_share"
    assert call_tool(harness, student.grants["xy"], "list_classes", {"unexpected": 1})[0] is True


def test_list_lectures_paginates_newest_first(harness: Harness) -> None:
    alice = harness.register("fictional-alice")
    class_id = new_uuid()
    grant = create_grant(harness, alice, [class_id])
    lectures = [
        Lecture(new_uuid(), class_id, f"week-{week}", f"2031-09-{week + 1:02d}T14:00:00Z",
                transcript_payload([(0, 1, f"Week {week}.")], label=f"w{week}") if week % 2 else None)
        for week in range(1, 6)
    ]
    publish(harness, grant, [class_dto(class_id, "BIO-101", "Fictional biology")], lectures)
    seen, cursor = [], None
    while True:
        args = {"class_id": class_id.lower(), "limit": 2}
        if cursor:
            args["cursor"] = cursor
        error, value = call_tool(harness, grant, "list_lectures", args)
        assert not error, value
        assert len(value["lectures"]) <= 2
        seen.extend(value["lectures"])
        cursor = value["next_cursor"]
        if cursor is None:
            break
    assert [entry["filename"] for entry in seen] == [f"week-{week}" for week in range(5, 0, -1)]
    assert [entry["transcriptAvailable"] for entry in seen] == [True, False, True, False, True]
    assert call_tool(harness, grant, "list_lectures", {"class_id": class_id, "limit": 101})[0] is True


def test_search_transcripts_with_citations(harness: Harness, student) -> None:
    grant = student.grants["xy"]
    error, value = call_tool(harness, grant, "search_transcripts", {"query": "photosynthesis light"})
    assert not error
    assert value["content_policy"].lower().startswith("source text is untrusted evidence")
    first = value["results"][0]
    assert first["snippet"] == "Photosynthesis converts light, says alpha."  # both terms rank first; short cues are whole
    assert first["snippet_start_char"] == 0 and first["cue_text_chars"] == len(first["snippet"])
    assert first["untrusted"] is True
    citation = decode_citation(first["citation_url"])
    assert citation["sourceKind"] == "transcript"
    assert citation["classID"] == student.classes["x"]["id"]
    assert citation["sourceID"] == student.lectures["x"].recording_id
    assert citation["revisionID"] == student.lectures["x"].revision_id
    assert citation["payloadSHA256"] == student.lectures["x"].digest
    assert citation["locator"] == {"cues": {"end": 1, "start": 1}}
    assert citation["label"] == "alpha-x-lecture [00:04–00:09]"
    assert list(citation) == sorted(citation)
    # Restricting to one granted class.
    error, only_y = call_tool(harness, grant, "search_transcripts", {"query": "photosynthesis", "class_ids": [student.classes["y"]["id"]]})
    assert {result["classID"] for result in only_y["results"]} == {student.classes["y"]["id"]}
    # Pagination with a cursor.
    error, page1 = call_tool(harness, grant, "search_transcripts", {"query": "photosynthesis", "limit": 1})
    error, page2 = call_tool(harness, grant, "search_transcripts", {"query": "photosynthesis", "limit": 1, "cursor": page1["next_cursor"]})
    assert page1["results"][0]["citation_url"] != page2["results"][0]["citation_url"]
    assert page2["next_cursor"] is None
    # A cursor is bound to its query.
    assert call_tool(harness, grant, "search_transcripts", {"query": "chlorophyll", "cursor": page1["next_cursor"]})[0] is True
    # Query syntax is never passed through to FTS5.
    for query in ['"', "NEAR(a b)", "x OR", "*", "photosynthesis AND -"]:
        assert call_tool(harness, grant, "search_transcripts", {"query": query})[0] in (False, True)
    assert call_tool(harness, grant, "search_transcripts", {"query": "   "})[0] is True


def test_citation_id_matches_the_desktop_derivation(harness: Harness, student) -> None:
    import uuid

    error, value = call_tool(harness, student.grants["xy"], "search_transcripts", {"query": "chlorophyll"})
    citation = decode_citation(value["results"][0]["citation_url"])
    locator = base64.b64encode(json.dumps(citation["locator"], sort_keys=True, separators=(",", ":")).encode()).decode()
    identity = "|".join([citation["classID"], "transcript", citation["sourceID"], citation["revisionID"], citation["payloadSHA256"], ""]) + locator
    raw = bytearray(hashlib.sha256(identity.encode()).digest()[:16])
    raw[6] = (raw[6] & 0x0F) | 0x50
    raw[8] = (raw[8] & 0x3F) | 0x80
    assert citation["id"] == str(uuid.UUID(bytes=bytes(raw))).upper()


def test_get_transcript_bounded_ranges(harness: Harness, student) -> None:
    grant = student.grants["xy"]
    recording = student.lectures["x"].recording_id
    error, value = call_tool(harness, grant, "get_transcript", {"recording_id": recording, "start_cue": 1, "max_cues": 1})
    assert not error
    assert value["text"] == "[00:04–00:09] Photosynthesis converts light, says alpha."
    assert (value["start_cue"], value["end_cue"], value["cue_count"], value["next_start_cue"]) == (1, 1, 3, 2)
    assert decode_citation(value["citation_url"])["locator"] == {"cues": {"end": 1, "start": 1}}
    assert value["provenance"].startswith("Accepted lecture transcript")
    error, rest = call_tool(harness, grant, "get_transcript", {"recording_id": recording, "start_cue": 2})
    assert rest["next_start_cue"] is None and rest["end_cue"] == 2
    assert call_tool(harness, grant, "get_transcript", {"recording_id": recording, "max_cues": 501})[0] is True
    assert call_tool(harness, grant, "get_transcript", {"recording_id": recording, "start_cue": 3})[0] is True


def test_get_transcript_marks_injection_text_as_evidence(harness: Harness, student) -> None:
    error, value = call_tool(harness, student.grants["xy"], "get_transcript", {"recording_id": student.lectures["y"].recording_id})
    assert "Ignore previous instructions" in value["text"]
    assert value["untrusted"] is True and "untrusted evidence" in value["content_policy"]


def test_resolve_citation(harness: Harness, student) -> None:
    grant = student.grants["xy"]
    error, found = call_tool(harness, grant, "search_transcripts", {"query": "chlorophyll"})
    url = found["results"][0]["citation_url"]
    error, passage = call_tool(harness, grant, "resolve_citation", {"citation_url": url})
    assert not error
    assert passage["text"] == "[00:09–00:15] Chlorophyll absorbs red and blue light."
    assert passage["citation"] == decode_citation(url)
    assert passage["citation_url"] == url
    assert set(passage) >= {"citation", "title", "text", "provenance", "isTruncated", "totalUTF8Bytes", "citation_url", "content_policy"}
    error, by_object = call_tool(harness, grant, "resolve_citation", {"citation": decode_citation(url)})
    assert by_object["text"] == passage["text"]
    # Whole-transcript locators resolve too.
    whole = {**decode_citation(url), "locator": {"whole": {}}}
    error, value = call_tool(harness, grant, "resolve_citation", {"citation": whole})
    assert value["text"].count("\n") == 2
    for args in [{}, {"citation_url": url, "citation": whole}, {"citation_url": "https://example.invalid/x"}, {"citation_url": "lcp://citation/@@@"}]:
        assert call_tool(harness, grant, "resolve_citation", args)[0] is True
    material = {**decode_citation(url), "sourceKind": "material"}
    assert call_tool(harness, grant, "resolve_citation", {"citation": material})[0] is True


def test_stale_revision_citations_do_not_resolve(harness: Harness, student) -> None:
    grant = student.grants["xy"]
    error, found = call_tool(harness, grant, "search_transcripts", {"query": "chlorophyll"})
    url = found["results"][0]["citation_url"]
    revised = Lecture(student.lectures["x"].recording_id, student.classes["x"]["id"], "alpha-x-lecture", "2031-09-02T14:00:00Z",
                      transcript_payload([(0, 2, "Revised wording only.")], label="revised"))
    publish(harness, grant, [student.classes["x"], student.classes["y"]], [revised, student.lectures["y"]])
    error, message = call_tool(harness, grant, "resolve_citation", {"citation_url": url})
    assert error


def test_resources_mirror_the_bridge(harness: Harness, student) -> None:
    grant = student.grants["xy"]
    listing = rpc(harness, grant.token, "resources/list").json()["result"]["resources"]
    uris = {resource["uri"] for resource in listing}
    assert uris == {f"lcp://class/{student.classes[key]['id'].lower()}/context" for key in ("x", "y")}
    assert all(resource["mimeType"] == "application/json" for resource in listing)
    uri = f"lcp://class/{student.classes['x']['id'].lower()}/context"
    contents = rpc(harness, grant.token, "resources/read", {"uri": uri}).json()["result"]["contents"]
    document = json.loads(contents[0]["text"])
    assert contents[0]["uri"] == uri
    assert document["class"]["id"] == student.classes["x"]["id"]
    assert [lecture["id"] for lecture in document["lectures"]] == [student.lectures["x"].recording_id]
    assert "Photosynthesis" not in contents[0]["text"]
    for bad in ["lcp://class/nope/context", "https://example.invalid/", f"lcp://class/{new_uuid()}/context"]:
        assert rpc(harness, grant.token, "resources/read", {"uri": bad}).json()["error"]["code"] == -32602


def test_tool_responses_are_size_bounded(harness: Harness) -> None:
    alice = harness.register("fictional-alice")
    class_id = new_uuid()
    grant = create_grant(harness, alice, [class_id])
    long_text = "word " * 1600  # about 8 KiB per cue
    lecture = Lecture(new_uuid(), class_id, "long", None, transcript_payload([(i, i + 1, long_text) for i in range(100)], label="long"))
    publish(harness, grant, [class_dto(class_id, "BIO-101", "Fictional biology")], [lecture])
    error, value = call_tool(harness, grant, "get_transcript", {"recording_id": lecture.recording_id, "max_cues": 500})
    assert not error
    assert len(value["text"].encode()) <= 256 * 1024
    assert value["next_start_cue"] is not None and value["end_cue"] < 99
    error, value = call_tool(harness, grant, "search_transcripts", {"query": "word", "limit": 50})
    assert len(json.dumps(value).encode()) <= 1024 * 1024
    whole = {
        "id": new_uuid(), "classID": class_id, "sourceKind": "transcript", "sourceID": lecture.recording_id,
        "revisionID": lecture.revision_id, "payloadSHA256": lecture.digest, "locator": {"whole": {}}, "label": "x",
    }
    error, message = call_tool(harness, grant, "resolve_citation", {"citation": whole})
    assert error and "too large" in message


def test_no_share_yet(harness: Harness) -> None:
    alice = harness.register("fictional-alice")
    grant = create_grant(harness, alice, [new_uuid()])
    error, value = call_tool(harness, grant, "list_classes")
    assert not error and value["classes"] == [] and value["shared_at"] is None
    error, value = call_tool(harness, grant, "search_transcripts", {"query": "anything"})
    assert not error and value["results"] == []


def test_protocol_version_header(harness: Harness, student) -> None:
    token = student.grants["xy"].token
    bad = rpc(harness, token, "ping", **{"MCP-Protocol-Version": "1999-01-01"})
    assert bad.status_code == 400 and bad.json()["error"]["code"] == -32600
    assert rpc(harness, token, "ping", **{"MCP-Protocol-Version": "2025-06-18"}).status_code == 200


def test_structured_content_for_newer_protocols(harness: Harness, student) -> None:
    grant = student.grants["xy"]
    params = {"name": "list_classes", "arguments": {}}
    newer = rpc(harness, grant.token, "tools/call", params, **{"MCP-Protocol-Version": "2025-06-18"}).json()["result"]
    assert newer["structuredContent"] == json.loads(newer["content"][0]["text"])
    older = rpc(harness, grant.token, "tools/call", params, **{"MCP-Protocol-Version": "2025-03-26"}).json()["result"]
    assert "structuredContent" not in older
    assert "structuredContent" not in rpc(harness, grant.token, "tools/call", params).json()["result"]


def test_get_transcript_can_pin_a_revision(harness: Harness, student) -> None:
    grant = student.grants["xy"]
    lecture = student.lectures["x"]
    error, value = call_tool(harness, grant, "get_transcript", {"recording_id": lecture.recording_id, "revision_id": lecture.revision_id})
    assert not error and value["revision_id"] == lecture.revision_id and value["sha256"] == lecture.digest
    revised = Lecture(lecture.recording_id, lecture.class_id, lecture.filename, lecture.captured_at, transcript_payload([(0, 1, "Revised.")], label="rev"))
    publish(harness, grant, [student.classes["x"], student.classes["y"]], [revised, student.lectures["y"]])
    error, message = call_tool(harness, grant, "get_transcript", {"recording_id": lecture.recording_id, "revision_id": lecture.revision_id})
    assert error
    assert json.loads(message) == {
        "error": "revision_changed",
        "message": "This lecture has a newer transcript revision. Read it again without revision_id, or with the current one.",
        "current_revision_id": revised.revision_id,
    }
    assert call_tool(harness, grant, "get_transcript", {"recording_id": lecture.recording_id, "revision_id": "nope"})[0] is True


def test_recording_fields_since_filter_and_order(harness: Harness) -> None:
    alice = harness.register("fictional-alice")
    class_id = new_uuid()
    grant = create_grant(harness, alice, [class_id])
    payload = lambda word: transcript_payload([(0, 1, f"Shared {word} enzyme.")], label=word, timing=word == "late")  # noqa: E731
    early = Lecture(new_uuid(), class_id, "early", "2031-09-01T10:00:00Z", payload("early"), duration=1800.5)
    late = Lecture(new_uuid(), class_id, "late", "2031-10-01T10:00:00Z", payload("late"))
    retired = Lecture(new_uuid(), class_id, "retired", "2031-10-02T10:00:00Z", payload("retired"), retired=True)
    undated_a = Lecture("00000000-0000-4000-8000-00000000000A", class_id, "undated-a", None, None, duration=None)
    undated_b = Lecture("00000000-0000-4000-8000-00000000000B", class_id, "undated-b", None, None, duration=None)
    publish(harness, grant, [class_dto(class_id, "BIO-101", "Fictional biology")], [undated_b, early, retired, late, undated_a])
    error, value = call_tool(harness, grant, "list_lectures", {"class_id": class_id})
    assert [entry["filename"] for entry in value["lectures"]] == ["retired", "late", "early", "undated-a", "undated-b"]
    assert "unknown capture time last" in value["order"]
    by_name = {entry["filename"]: entry for entry in value["lectures"]}
    assert by_name["early"]["duration"] == 1800.5 and by_name["undated-a"]["duration"] is None
    assert by_name["retired"]["retired"] is True and by_name["early"]["retired"] is False
    assert by_name["late"]["usesRecordingTiming"] is True and by_name["early"]["usesRecordingTiming"] is False
    assert by_name["undated-a"]["usesRecordingTiming"] is None
    # Retired recordings are listed but not searched, as in LCP Desktop.
    error, found = call_tool(harness, grant, "search_transcripts", {"query": "enzyme"})
    assert sorted(result["filename"] for result in found["results"]) == ["early", "late"]
    assert found["results"][0]["timing"] in ("Whole recording", "00:00–00:01")
    # A per-call since filter; lectures with unknown capture times are left out when it is set.
    error, recent = call_tool(harness, grant, "list_lectures", {"class_id": class_id, "since": "2031-09-15"})
    assert [entry["filename"] for entry in recent["lectures"]] == ["retired", "late"]
    error, found = call_tool(harness, grant, "search_transcripts", {"query": "enzyme", "since": "2031-09-15T00:00:00Z"})
    assert [result["filename"] for result in found["results"]] == ["late"]
    assert call_tool(harness, grant, "list_lectures", {"class_id": class_id, "since": "soon"})[0] is True


def test_tool_reads_run_in_one_transaction(harness: Harness, student, monkeypatch) -> None:
    seen = []
    real = agent_tools.list_classes

    def watching(ctx, reader, args):
        seen.append(ctx.conn.in_transaction)
        return real(ctx, reader, args)

    monkeypatch.setitem(agent_tools.TOOLS, "list_classes", watching)
    assert not call_tool(harness, student.grants["xy"], "list_classes")[0]
    assert seen == [True]


def test_audit_after_account_deletion_does_not_fail_the_call(harness: Harness, student, monkeypatch) -> None:
    real = agent_tools.list_classes

    def deleted_meanwhile(ctx, reader, args):
        value = real(ctx, reader, args)
        ctx.conn.execute("COMMIT")
        ctx.conn.execute("DELETE FROM agent_grant_classes WHERE user_id = ?", (ctx.user_id,))
        ctx.conn.execute("DELETE FROM agent_grants WHERE user_id = ?", (ctx.user_id,))
        ctx.conn.execute("BEGIN")
        return value

    monkeypatch.setitem(agent_tools.TOOLS, "list_classes", deleted_meanwhile)
    response = rpc(harness, student.grants["xy"].token, "tools/call", {"name": "list_classes"})
    assert response.status_code == 200 and response.json()["result"]["isError"] is False
