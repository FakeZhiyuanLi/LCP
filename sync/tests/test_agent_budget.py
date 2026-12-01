"""Per-call response budgets (max_bytes) for every agent tool, with fictional data only.

Every tool result must fit max_bytes as UTF-8 JSON text, always make progress, and
page without loss or duplication, including transcript cues split into several parts.
"""

import base64
import json
from pathlib import Path

import pytest

from agent_fixtures import Lecture, class_dto, create_grant, new_uuid, publish, rpc, transcript_payload
from conftest import Harness
from lcp_sync import agent_tools
from lcp_sync.agent_citations import timing_label
from lcp_sync.config import ConfigError, parse_config

LARGE = 1024 * 1024
BUDGETS = [2_000, 6_000, None, LARGE]  # None: the server default
TOOLS = ("list_classes", "list_lectures", "search_transcripts", "get_transcript", "resolve_citation")
MAX_CUE_BYTES = 16 * 1024
ELLIPSIS = "…"

# Text with escapes (quotes, backslashes, tabs, newlines), accents, CJK and emoji.
PHRASES = [
    "The enzyme lowers activation energy.",
    "Café naïve résumé façade, déjà vu.",
    "光合作用把光能转化为化学能。",
    "Emoji check 🌱🔬🧪 done.",
    'She said "quote" and C:\\path\\file.',
    "Tab\tseparated\nand a newline inside.",
    "Ñandú über straße ångström.",
]


def filled(seed: int, limit: int = MAX_CUE_BYTES - 16) -> str:
    """Mixed text close to the 16 KiB cue limit."""
    parts, size, index = [], 0, seed
    while True:
        phrase = PHRASES[index % len(PHRASES)] + " "
        if size + len(phrase.encode()) > limit:
            break
        parts.append(phrase)
        size += len(phrase.encode())
        index += 1
    return "".join(parts).rstrip(" ")


NO_SPACE_CUE = ("光合作用" * 1300)[: MAX_CUE_BYTES // 3]  # no whitespace: split by code point
LONG_CUES = [
    filled(0),
    "Short opening cue about the enzyme.",
    NO_SPACE_CUE,
    filled(3),
    "",
    "🌱" * (MAX_CUE_BYTES // 4),
    filled(5),
    "Closing remark with the word enzyme.",
]


def cue_rows(texts: list[str]) -> list[tuple[float, float, str]]:
    return [(i * 10.0, i * 10.0 + 9.0, text) for i, text in enumerate(texts)]


def rendered_lines(texts: list[str]) -> list[str]:
    return [f"[{timing_label(i * 10.0, i * 10.0 + 9.0, False)}] {text}" for i, text in enumerate(texts)]


def rendered(texts: list[str]) -> str:
    return "\n".join(rendered_lines(texts))


class Budgeted:
    """One account, one grant over several classes, with long and many-result lectures."""

    def __init__(self, harness: Harness, class_count: int = 3) -> None:
        self.harness = harness
        account = harness.register("fictional-budget")
        self.class_ids = [new_uuid() for _ in range(class_count)]
        self.grant = create_grant(harness, account, self.class_ids, name="Fictional budget agent")
        self.classes = [
            class_dto(class_id, f"BUD-{i:03d}", f"Fictional biochemistry {i} — café 光合作用 🌱 " + "é" * 40)
            for i, class_id in enumerate(self.class_ids)
        ]
        main = self.class_ids[0]
        self.long = Lecture(new_uuid(), main, "long-lecture — café 光合作用 🌱", "2031-09-02T14:00:00Z",
                            transcript_payload(cue_rows(LONG_CUES), label="long"))
        many_texts = []
        for i in range(90):
            if i % 15 == 7:
                many_texts.append(filled(i, 9_000) + f" late enzyme {i} " + filled(i + 1, 4_000))
            else:
                many_texts.append(f"Cue {i}: {PHRASES[i % len(PHRASES)]} The enzyme number {i} — 光合作用 🌱.")
        self.many_texts = many_texts
        self.many = Lecture(new_uuid(), main, "many-results 🧪", "2031-09-03T14:00:00Z",
                            transcript_payload(cue_rows(many_texts), label="many"))
        self.short_texts = [f"Short cue {i} about chlorophyll, ångström {i}." for i in range(30)]
        self.short = Lecture(new_uuid(), main, "short-cues", "2031-09-04T14:00:00Z",
                             transcript_payload(cue_rows(self.short_texts), label="short"))
        self.filler = [
            Lecture(new_uuid(), main, f"week-{week:02d} lecture — résumé 光合作用 🌱", f"2031-10-{week:02d}T14:00:00Z", None)
            for week in range(1, 29)
        ]
        self.lectures = [self.long, self.many, self.short, *self.filler]
        publish(harness, self.grant, self.classes, self.lectures)

    def call(self, name: str, arguments: dict, max_bytes: int | None = None, **headers: str) -> tuple[bool, object, str]:
        """(is_error, value or message, raw text); advances the fake clock to stay under the rate limit."""
        self.harness.clock.advance(1.0)
        if max_bytes is not None:
            arguments = {**arguments, "max_bytes": max_bytes}
        response = rpc(self.harness, self.grant.token, "tools/call", {"name": name, "arguments": arguments}, **headers)
        assert response.status_code == 200, response.text
        result = response.json()["result"]
        text = result["content"][0]["text"]
        if result["isError"]:
            return True, text, text
        if "structuredContent" in result:
            assert result["structuredContent"] == json.loads(text)
        return False, json.loads(text), text

    def ok(self, name: str, arguments: dict, max_bytes: int | None = None) -> dict:
        error, value, text = self.call(name, arguments, max_bytes)
        assert not error, value
        limit = max_bytes if max_bytes is not None else agent_tools.DEFAULT_MAX_BYTES
        assert len(text.encode()) <= limit, (name, len(text.encode()), limit)
        assert len(json.dumps(value, sort_keys=True, ensure_ascii=False).encode()) <= limit
        return value


@pytest.fixture
def share(harness: Harness) -> Budgeted:
    return Budgeted(harness)


def page_transcript(share: Budgeted, recording_id: str, max_bytes: int | None, mode: str) -> list[dict]:
    pages: list[dict] = []
    args: dict = {"recording_id": recording_id}
    while True:
        page = share.ok("get_transcript", args, max_bytes)
        pages.append(page)
        assert len(pages) < 5_000
        if mode == "cursor":
            if page["next_cursor"] is None:
                assert page["next_start_cue"] is None
                break
            args = {"cursor": page["next_cursor"]}
        elif mode == "positions":
            if page["next_start_cue"] is None:
                assert page["next_cursor"] is None
                break
            args = {"recording_id": recording_id, "start_cue": page["next_start_cue"], "start_char": page["next_start_char"]}
        else:  # an older client: start_cue only
            if page["next_start_cue"] is None:
                break
            assert page["next_start_char"] == 0 and page["partial"] is False
            args = {"recording_id": recording_id, "start_cue": page["next_start_cue"]}
    return pages


def joined(pages: list[dict]) -> str:
    """Concatenate page texts: a newline between pages unless the previous one ended mid-cue."""
    text, previous_partial = "", False
    for index, page in enumerate(pages):
        if index and not previous_partial:
            text += "\n"
        text += page["text"]
        previous_partial = page["partial"]
    return text


def decode_citation(url: str) -> dict:
    encoded = url.removeprefix("lcp://citation/")
    return json.loads(base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4)))


# Budgets on every tool ------------------------------------------------------------------------


@pytest.mark.parametrize("max_bytes", BUDGETS)
def test_every_tool_stays_within_the_budget(share: Budgeted, max_bytes: int | None) -> None:
    share.ok("list_classes", {}, max_bytes)
    share.ok("list_lectures", {"class_id": share.class_ids[0], "limit": 100}, max_bytes)
    share.ok("search_transcripts", {"query": "enzyme café 光合作用", "limit": 50}, max_bytes)
    for recording in (share.long, share.many, share.short):
        share.ok("get_transcript", {"recording_id": recording.recording_id, "max_cues": 500}, max_bytes)
    whole = {
        "id": new_uuid(), "classID": share.class_ids[0], "sourceKind": "transcript", "sourceID": share.long.recording_id,
        "revisionID": share.long.revision_id, "payloadSHA256": share.long.digest, "locator": {"whole": {}}, "label": "whole",
    }
    share.ok("resolve_citation", {"citation": whole}, max_bytes)


def test_budget_holds_for_structured_content(share: Budgeted) -> None:
    for name, args in [("get_transcript", {"recording_id": share.long.recording_id}), ("search_transcripts", {"query": "enzyme"})]:
        error, value, text = share.call(name, args, 2_000, **{"MCP-Protocol-Version": "2025-06-18"})
        assert not error and len(text.encode()) <= 2_000
        assert len(json.dumps(value, sort_keys=True, ensure_ascii=False).encode()) <= 2_000


def test_configured_default_budget(tmp_path: Path) -> None:
    harness = Harness(tmp_path, agent_default_max_bytes=3_000)
    share = Budgeted(harness)
    error, value, text = share.call("get_transcript", {"recording_id": share.long.recording_id})
    assert not error and 2_500 < len(text.encode()) <= 3_000
    error, value, text = share.call("get_transcript", {"recording_id": share.long.recording_id}, 5_000)
    assert not error and 4_500 < len(text.encode()) <= 5_000


def test_config_setting_is_validated() -> None:
    assert parse_config({"data_dir": "/data/lcp"}).agent_default_max_bytes == 6_000
    assert parse_config({"data_dir": "/data/lcp", "agent_default_max_bytes": 2_000}).agent_default_max_bytes == 2_000
    assert parse_config({"data_dir": "/data/lcp", "agent_default_max_bytes": LARGE}).agent_default_max_bytes == LARGE
    for bad in (1_999, LARGE + 1, "6000", True, 6000.0):
        with pytest.raises(ConfigError):
            parse_config({"data_dir": "/data/lcp", "agent_default_max_bytes": bad})


def test_max_bytes_is_documented_for_every_tool(share: Budgeted) -> None:
    tools = rpc(share.harness, share.grant.token, "tools/list").json()["result"]["tools"]
    assert {tool["name"] for tool in tools} == set(TOOLS)
    for tool in tools:
        schema = tool["inputSchema"]["properties"]["max_bytes"]
        assert schema["type"] == "integer" and schema["minimum"] == 2_000 and schema["maximum"] == LARGE
        assert "6000" in schema["description"].replace(",", "")
    descriptions = {tool["name"]: tool["description"] for tool in tools}
    assert "next_cursor" in descriptions["get_transcript"] and "next_start_char" in descriptions["get_transcript"]
    assert "resolve_citation" in descriptions["search_transcripts"] or "get_transcript" in descriptions["search_transcripts"]


@pytest.mark.parametrize("name", TOOLS)
def test_invalid_max_bytes_is_a_tool_error(share: Budgeted, name: str) -> None:
    base = {
        "list_classes": {},
        "list_lectures": {"class_id": share.class_ids[0]},
        "search_transcripts": {"query": "enzyme"},
        "get_transcript": {"recording_id": share.short.recording_id},
        "resolve_citation": {"citation_url": share.ok("search_transcripts", {"query": "chlorophyll"})["results"][0]["citation_url"]},
    }[name]
    for bad in (1_999, 0, -1, LARGE + 1, "6000", True, 2_500.0, None):
        error, message, _ = share.call(name, {**base, "max_bytes": bad})
        assert error and "max_bytes" in message, (name, bad, message)


# get_transcript ------------------------------------------------------------------------------


@pytest.mark.parametrize("max_bytes", [2_000, 6_000, None])
@pytest.mark.parametrize("mode", ["cursor", "positions"])
def test_transcript_paging_reconstructs_the_text(share: Budgeted, max_bytes: int | None, mode: str) -> None:
    pages = page_transcript(share, share.long.recording_id, max_bytes, mode)
    assert joined(pages) == rendered(LONG_CUES)
    # Long cues were split into several parts, and every page made progress.
    assert any(page["partial"] for page in pages)
    assert any(page["start_char"] > 0 for page in pages)
    positions = [(page["start_cue"], page["start_char"]) for page in pages]
    assert positions == sorted(set(positions))
    for page in pages:
        locator = decode_citation(page["citation_url"])["locator"]
        assert locator == {"cues": {"start": page["start_cue"], "end": page["end_cue"]}}
        assert page["revision_id"] == share.long.revision_id
        if page["partial"]:
            assert page["next_start_cue"] == page["end_cue"] and page["next_start_char"] > 0
        elif page["next_start_cue"] is not None:
            assert page["next_start_cue"] == page["end_cue"] + 1 and page["next_start_char"] == 0
        else:
            assert page["next_start_char"] is None and page["next_cursor"] is None
    if max_bytes == 2_000:
        split = [page for page in pages if page["end_cue"] == 2]  # the cue without whitespace
        assert len(split) >= 3


def test_split_prefers_whitespace(share: Budgeted) -> None:
    page = share.ok("get_transcript", {"recording_id": share.long.recording_id}, 2_000)
    assert page["partial"] and page["end_cue"] == 0
    cut = page["next_start_char"]
    assert LONG_CUES[0][cut - 1].isspace() and not LONG_CUES[0][cut].isspace()


def test_max_cues_still_caps_pages(share: Budgeted) -> None:
    page = share.ok("get_transcript", {"recording_id": share.short.recording_id, "max_cues": 3}, LARGE)
    assert (page["start_cue"], page["end_cue"], page["next_start_cue"], page["next_start_char"]) == (0, 2, 3, 0)
    assert page["partial"] is False
    assert page["text"] == "\n".join(rendered_lines(share.short_texts)[:3])


def test_start_cue_only_clients_page_unchanged(share: Budgeted) -> None:
    pages = page_transcript(share, share.short.recording_id, 2_000, "start_cue")
    assert len(pages) > 1
    assert "\n".join(page["text"] for page in pages) == rendered(share.short_texts)
    for page in pages:
        assert set(page) >= {"recording", "revision_id", "sha256", "title", "provenance", "start_cue", "end_cue", "cue_count",
                             "next_start_cue", "text", "untrusted", "citation_url", "content_policy", "mode"}
    first = pages[0]
    assert first["start_char"] == 0 and first["cue_count"] == 30
    # Pages without split cues: start_cue + max_cues behaves as before.
    error, value, _ = share.call("get_transcript", {"recording_id": share.short.recording_id, "start_cue": 1, "max_cues": 1})
    assert value["text"] == rendered_lines(share.short_texts)[1]
    assert (value["start_cue"], value["end_cue"], value["next_start_cue"], value["next_start_char"]) == (1, 1, 2, 0)


def test_last_page_has_no_continuation(share: Budgeted) -> None:
    value = share.ok("get_transcript", {"recording_id": share.short.recording_id, "start_cue": 29})
    assert value["next_start_cue"] is None and value["next_start_char"] is None and value["next_cursor"] is None
    assert value["partial"] is False


def test_start_char_validation(share: Budgeted) -> None:
    recording = share.long.recording_id
    page = share.ok("get_transcript", {"recording_id": recording, "start_cue": 0, "start_char": 100}, LARGE)
    assert page["text"].startswith(LONG_CUES[0][100:200]) and page["start_char"] == 100
    for bad in (-1, "1", True, 1.5, None, len(LONG_CUES[0]), 10**9):
        error, message, _ = share.call("get_transcript", {"recording_id": recording, "start_cue": 0, "start_char": bad})
        assert error and "start_char" in message, (bad, message)
    error, message, _ = share.call("get_transcript", {"recording_id": recording, "start_cue": 4, "start_char": 1})
    assert error and "start_char" in message  # the empty cue has no character 1
    assert not share.call("get_transcript", {"recording_id": recording, "start_cue": 4, "start_char": 0})[0]


def test_transcript_cursor_rules(harness: Harness, share: Budgeted) -> None:
    recording = share.long.recording_id
    first = share.ok("get_transcript", {"recording_id": recording}, 2_000)
    cursor = first["next_cursor"]
    assert isinstance(cursor, str) and len(cursor) <= 512
    # The cursor carries its own position; mixing it with explicit positions is refused.
    mismatched = ({"start_cue": 0}, {"start_char": 0}, {"recording_id": share.short.recording_id}, {"revision_id": share.short.revision_id})
    for extra in mismatched:
        error, message, _ = share.call("get_transcript", {"cursor": cursor, **extra})
        assert error, extra
    assert not share.call("get_transcript", {"cursor": cursor, "recording_id": recording.lower()})[0]
    assert not share.call("get_transcript", {"cursor": cursor, "revision_id": share.long.revision_id, "max_cues": 2})[0]
    # Tampered, foreign-tool and garbage cursors.
    body, mac = cursor.split(".")
    flipped = body[:-1] + ("A" if body[-1] != "A" else "B")
    search_cursor = share.ok("search_transcripts", {"query": "enzyme", "limit": 1})["next_cursor"]
    for bad in (flipped + "." + mac, body + "." + mac[:-1] + ("A" if mac[-1] != "A" else "B"), "nope", "", "a.b.c", 7, None,
                search_cursor, "x" * 600):
        error, message, _ = share.call("get_transcript", {"cursor": bad})
        assert error and "cursor" in message.lower(), bad
    error, message, _ = share.call("search_transcripts", {"query": "enzyme", "cursor": cursor})
    assert error and "cursor" in message.lower()
    error, message, _ = share.call("get_transcript", {})
    assert error


def test_transcript_cursor_is_bound_to_the_grant(harness: Harness, share: Budgeted) -> None:
    cursor = share.ok("get_transcript", {"recording_id": share.long.recording_id}, 2_000)["next_cursor"]
    other = create_grant(harness, share.grant.owner, share.class_ids, name="Second fictional agent")
    publish(harness, other, share.classes, share.lectures)
    harness.clock.advance(1.0)
    response = rpc(harness, other.token, "tools/call", {"name": "get_transcript", "arguments": {"cursor": cursor}})
    result = response.json()["result"]
    assert result["isError"] and "cursor" in result["content"][0]["text"].lower()


def test_transcript_cursor_reports_a_changed_revision(harness: Harness, share: Budgeted) -> None:
    cursor = share.ok("get_transcript", {"recording_id": share.long.recording_id}, 2_000)["next_cursor"]
    # An unrelated republish keeps the cursor usable.
    publish(harness, share.grant, share.classes, share.lectures)
    assert not share.call("get_transcript", {"cursor": cursor}, 2_000)[0]
    revised = Lecture(share.long.recording_id, share.long.class_id, share.long.filename, share.long.captured_at,
                      transcript_payload(cue_rows(["Revised fictional wording."]), label="revised"))
    publish(harness, share.grant, share.classes, [revised if lecture is share.long else lecture for lecture in share.lectures])
    error, message, _ = share.call("get_transcript", {"cursor": cursor})
    assert error and json.loads(message)["error"] == "revision_changed"
    assert json.loads(message)["current_revision_id"] == revised.revision_id


def test_transcript_cursor_loses_scope_with_the_class(harness: Harness, share: Budgeted) -> None:
    cursor = share.ok("get_transcript", {"recording_id": share.long.recording_id}, 2_000)["next_cursor"]
    publish(harness, share.grant, share.classes[1:], [])
    error, message, _ = share.call("get_transcript", {"cursor": cursor})
    assert error and message == agent_tools.OUT_OF_SCOPE


# search_transcripts --------------------------------------------------------------------------


def search_all(share: Budgeted, query: str, max_bytes: int | None, limit: int = 50) -> list[dict]:
    results, args = [], {"query": query, "limit": limit}
    while True:
        page = share.ok("search_transcripts", args, max_bytes)
        assert page["results"], "every page makes progress"
        results.extend(page["results"])
        if page["next_cursor"] is None:
            return results
        args = {"query": query, "limit": limit, "cursor": page["next_cursor"]}


def test_search_paging_returns_every_match_once(share: Budgeted) -> None:
    expected = [i for i, text in enumerate(share.many_texts) if "enzyme" in text]
    expected += [i for i, text in enumerate(LONG_CUES) if "enzyme" in text]
    large = search_all(share, "enzyme", LARGE)
    small = search_all(share, "enzyme", 2_000)
    keys = lambda results: [(result["recordingID"], result["cueIndex"]) for result in results]  # noqa: E731
    assert len(large) == len(set(keys(large))) == len(expected)
    assert keys(small) == keys(large)  # same order, nothing missing or repeated
    assert len(search_all(share, "enzyme", 2_000, limit=3)) == len(expected)


def test_search_snippets_are_bounded_and_contain_the_match(share: Budgeted) -> None:
    texts = {share.many.recording_id: share.many_texts, share.long.recording_id: LONG_CUES}
    results = search_all(share, "enzyme", LARGE)
    trimmed = 0
    for result in results:
        assert "text" not in result
        snippet = result["snippet"]
        full = texts[result["recordingID"]][result["cueIndex"]]
        assert result["cue_text_chars"] == len(full)
        assert len(snippet) <= agent_tools.SNIPPET_CHARS + 2
        assert "enzyme" in snippet.lower()
        core = snippet.removeprefix(ELLIPSIS).removesuffix(ELLIPSIS)
        start = result["snippet_start_char"]
        assert full[start:start + len(core)] == core
        assert snippet.startswith(ELLIPSIS) == (start > 0)
        assert snippet.endswith(ELLIPSIS) == (start + len(core) < len(full))
        if len(full) > agent_tools.SNIPPET_CHARS:
            trimmed += 1
        else:
            assert snippet == full
        assert result["untrusted"] is True and result["citation_url"].startswith("lcp://citation/")
    assert trimmed >= 6


def test_search_snippet_matches_accented_and_cjk_tokens(share: Budgeted) -> None:
    for query, needle in (("cafe", "Café"), ("光合作用把光能转化为化学能", "光合作用把光能转化为化学能")):
        results = share.ok("search_transcripts", {"query": query, "limit": 5}, 6_000)["results"]
        assert results
        for result in results:
            assert needle in result["snippet"]
            assert len(result["snippet"]) <= agent_tools.SNIPPET_CHARS + 2


# resolve_citation ----------------------------------------------------------------------------


def whole_citation(share: Budgeted) -> dict:
    return {
        "id": new_uuid(), "classID": share.class_ids[0], "sourceKind": "transcript", "sourceID": share.long.recording_id,
        "revisionID": share.long.revision_id, "payloadSHA256": share.long.digest, "locator": {"whole": {}}, "label": "whole",
    }


@pytest.mark.parametrize("max_bytes", [2_000, 6_000])
def test_resolve_citation_truncates_with_a_continuation(share: Budgeted, max_bytes: int) -> None:
    value = share.ok("resolve_citation", {"citation": whole_citation(share)}, max_bytes)
    full = rendered(LONG_CUES)
    assert value["isTruncated"] is True and value["totalUTF8Bytes"] == len(full.encode())
    assert full.startswith(value["text"]) and value["text"]
    continuation = value["continuation"]
    assert continuation["tool"] == "get_transcript"
    assert continuation["recording_id"] == share.long.recording_id and continuation["revision_id"] == share.long.revision_id
    assert continuation["end_cue"] == len(LONG_CUES) - 1
    # Following the cursor reads the rest of the passage exactly.
    pages = [{"text": value["text"], "partial": continuation["start_char"] > 0}]
    pages += page_transcript_from(share, {"cursor": continuation["cursor"]}, max_bytes)
    assert joined(pages) == full
    # So do the explicit positions.
    pages = [{"text": value["text"], "partial": continuation["start_char"] > 0}]
    pages += page_transcript_from(share, {"recording_id": continuation["recording_id"], "revision_id": continuation["revision_id"],
                                          "start_cue": continuation["start_cue"], "start_char": continuation["start_char"]}, max_bytes)
    assert joined(pages) == full


def page_transcript_from(share: Budgeted, args: dict, max_bytes: int) -> list[dict]:
    pages = []
    while True:
        page = share.ok("get_transcript", args, max_bytes)
        pages.append(page)
        if page["next_cursor"] is None:
            return pages
        args = {"cursor": page["next_cursor"]}


def test_resolve_citation_fits_when_small(share: Budgeted) -> None:
    url = share.ok("search_transcripts", {"query": "chlorophyll", "limit": 1})["results"][0]["citation_url"]
    value = share.ok("resolve_citation", {"citation_url": url}, 2_000)
    assert value["isTruncated"] is False and value["continuation"] is None
    assert value["totalUTF8Bytes"] == len(value["text"].encode())


def test_resolve_citation_range_continuation(share: Budgeted) -> None:
    citation = {**whole_citation(share), "locator": {"cues": {"start": 3, "end": 5}}}
    value = share.ok("resolve_citation", {"citation": citation}, 6_000)
    passage = "\n".join(rendered_lines(LONG_CUES)[3:6])
    assert value["isTruncated"] is True and passage.startswith(value["text"])
    assert value["totalUTF8Bytes"] == len(passage.encode())
    continuation = value["continuation"]
    assert continuation["end_cue"] == 5 and 3 <= continuation["start_cue"] <= 5


def test_resolve_citation_keeps_the_oversized_locator_error(harness: Harness) -> None:
    alice = harness.register("fictional-alice")
    class_id = new_uuid()
    grant = create_grant(harness, alice, [class_id])
    lecture = Lecture(new_uuid(), class_id, "huge", None, transcript_payload(cue_rows([filled(i) for i in range(40)]), label="huge"))
    publish(harness, grant, [class_dto(class_id, "BIO-101", "Fictional biology")], [lecture])
    whole = {
        "id": new_uuid(), "classID": class_id, "sourceKind": "transcript", "sourceID": lecture.recording_id,
        "revisionID": lecture.revision_id, "payloadSHA256": lecture.digest, "locator": {"whole": {}}, "label": "x",
    }
    response = rpc(harness, grant.token, "tools/call", {"name": "resolve_citation", "arguments": {"citation": whole, "max_bytes": 2_000}})
    result = response.json()["result"]
    assert result["isError"] and "too large" in result["content"][0]["text"]


# list_classes and list_lectures --------------------------------------------------------------


def test_list_classes_pages_within_the_budget(tmp_path: Path) -> None:
    harness = Harness(tmp_path, agent_index_quota_bytes=8_000_000)
    share = Budgeted(harness, class_count=64)
    for max_bytes in (2_000, 6_000, None, LARGE):
        seen, args = [], {}
        while True:
            page = share.ok("list_classes", args, max_bytes)
            assert page["classes"]
            assert page["mode"] == "agent_share" and "token_expires_at" in page and page["share_seq"] == share.grant.seq
            seen.extend(entry["id"] for entry in page["classes"])
            if page["next_cursor"] is None:
                break
            args = {"cursor": page["next_cursor"]}
        assert sorted(seen) == sorted(share.class_ids) and len(seen) == len(set(seen))
        if max_bytes == LARGE:
            assert len(seen) == 64
    error, message, _ = share.call("list_classes", {"cursor": "nope"})
    assert error and "cursor" in message.lower()


def test_list_lectures_pages_within_the_budget(share: Budgeted) -> None:
    for max_bytes in (2_000, 6_000, None, LARGE):
        seen, args = [], {"class_id": share.class_ids[0], "limit": 100}
        while True:
            page = share.ok("list_lectures", args, max_bytes)
            assert page["lectures"] and page["total"] == len(share.lectures)
            seen.extend(entry["id"] for entry in page["lectures"])
            if page["next_cursor"] is None:
                break
            args = {"class_id": share.class_ids[0], "limit": 100, "cursor": page["next_cursor"]}
        assert sorted(seen) == sorted(lecture.recording_id for lecture in share.lectures)
        assert len(seen) == len(set(seen))


def test_too_small_budget_for_metadata_is_a_clear_error(harness: Harness) -> None:
    alice = harness.register("fictional-alice")
    class_id = new_uuid()
    grant = create_grant(harness, alice, [class_id])
    huge = class_dto(class_id, "🌱" * 64, "🧪" * 256)
    huge["instructor"] = "\u0001" * 256  # escapes to six bytes each
    huge["term"] = "\u0002" * 128
    publish(harness, grant, [huge], [])
    response = rpc(harness, grant.token, "tools/call", {"name": "list_classes", "arguments": {"max_bytes": 2_000}})
    result = response.json()["result"]
    assert result["isError"] and "max_bytes" in result["content"][0]["text"]
    needed = int("".join(ch for ch in result["content"][0]["text"].split("at least")[1] if ch.isdigit()))
    response = rpc(harness, grant.token, "tools/call", {"name": "list_classes", "arguments": {"max_bytes": needed}})
    result = response.json()["result"]
    assert not result["isError"] and len(result["content"][0]["text"].encode()) <= needed


def test_minimum_budget_reads_real_world_cue_sizes(share: Budgeted) -> None:
    """A transcript page at 2,000 bytes still carries a useful amount of text."""
    page = share.ok("get_transcript", {"recording_id": share.long.recording_id}, 2_000)
    assert len(page["text"].encode()) >= 200
