"""Sentence-level transcripts (build 112) have hundreds of small cues per lecture, and their
payload carries a compact word list. Paging, budgets and citations must hold up."""

import json

from agent_fixtures import Lecture, call_tool, class_dto, create_grant, new_uuid, publish, transcript_payload
from conftest import Harness

CUE_COUNT = 1500


def sentence_lecture() -> bytes:
    cues = [(index * 2.4, index * 2.4 + 2.2, f"Sentence {index} says the fictional heap keeps its smallest key at the root.")
            for index in range(CUE_COUNT)]
    document = json.loads(transcript_payload(cues, label="sentences"))
    # The desktop now stores word timings and the provider's transcript ID beside the cues.
    document["words"] = {"v": 1, "s": ["speaker_0"], "w": [[index * 400, 320, 0, "word"] for index in range(CUE_COUNT * 12)]}
    document["transcription_id"] = "fictional-transcription"
    document["timing_source"] = "words"
    return json.dumps(document, sort_keys=True).encode()


def test_get_transcript_pages_through_many_small_cues(harness: Harness) -> None:
    account = harness.register("fictional-many-cues")
    class_id = new_uuid()
    grant = create_grant(harness, account, [class_id])
    lecture = Lecture(new_uuid(), class_id, "sentences", "2031-09-02T14:00:00Z", sentence_lecture())
    publish(harness, grant, [class_dto(class_id, "FIC-046", "Fictional structures")], [lecture])

    budget = 6_000
    seen: list[int] = []
    cursor = None
    pages = 0
    while True:
        args = {"recording_id": lecture.recording_id, "max_bytes": budget}
        if cursor:
            args["cursor"] = cursor
        error, value = call_tool(harness, grant, "get_transcript", args)
        assert not error, value
        assert len(json.dumps(value, sort_keys=True, ensure_ascii=False).encode()) <= budget
        seen.extend(range(value["start_cue"], value["end_cue"] + 1))
        assert value["cue_count"] == CUE_COUNT
        cursor = value["next_cursor"]
        pages += 1
        if cursor is None:
            break
    assert pages > 10
    assert sorted(set(seen)) == list(range(CUE_COUNT)), "Every cue is read, in order, none skipped"


def test_search_pages_and_citations_resolve_over_many_cues(harness: Harness) -> None:
    account = harness.register("fictional-many-hits")
    class_id = new_uuid()
    grant = create_grant(harness, account, [class_id])
    lecture = Lecture(new_uuid(), class_id, "sentences", "2031-09-02T14:00:00Z", sentence_lecture())
    publish(harness, grant, [class_dto(class_id, "FIC-046", "Fictional structures")], [lecture])

    citations: list[str] = []
    cursor = None
    while True:
        args = {"query": "smallest", "limit": 50, "max_bytes": 20_000}
        if cursor:
            args["cursor"] = cursor
        error, value = call_tool(harness, grant, "search_transcripts", args)
        assert not error, value
        assert len(json.dumps(value, sort_keys=True, ensure_ascii=False).encode()) <= 20_000
        citations.extend(result["citation_url"] for result in value["results"])
        cursor = value["next_cursor"]
        if cursor is None:
            break
    assert len(set(citations)) == CUE_COUNT
    error, resolved = call_tool(harness, grant, "resolve_citation", {"citation_url": citations[-1], "max_bytes": 4_000})
    assert not error, resolved
    assert "smallest key" in resolved["text"]
