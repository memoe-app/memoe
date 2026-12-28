"""Meetings as a source of recall (recall/meetings.py)."""

import json
import os
import time

from claimstore.recall import index, meetings, service


def meeting(root, name, *, title="Pricing review with Dana", started="2026-12-01T15:00:00Z",
            summary=None, transcript=None, clean=None, meta=None):
    d = root / name
    d.mkdir(parents=True)
    (d / "meeting.json").write_text(json.dumps(dict({"startedAt": started, "eventTitle": title,
                                                     "summarised": True}, **(meta or {}))))
    if summary is not None:
        (d / "summary.md").write_text(summary)
    if transcript is not None:
        (d / "transcript.txt").write_text(transcript)
    if clean is not None:
        (d / "transcript-clean.txt").write_text(clean)
    return d


SUMMARY = ("# Pricing review with Dana\n\n_Tuesday 1 December 2026, 10:00 · 45:00_\n\n"
           "Dana agreed the Pro plan moves to $14 a month from January.\n")
LINES = "\n".join("[%02d:%02d] them (speaker 1): line %d about the onboarding checklist" % (
    m // 60, m % 60, m) for m in range(0, 3600, 20))


def test_a_meeting_becomes_dated_titled_units(tmp_path):
    d = meeting(tmp_path, "2026-12-01-1000", summary=SUMMARY, transcript=LINES)
    units = meetings.units_for(d)
    notes = [u for u in units if ":s0:" in u.id]
    assert notes and "Pro plan moves to $14" in notes[0].text
    assert notes[0].text.startswith("Meeting \u201cPricing review with Dana\u201d, " +
                                    time.strftime("%Y-%m-%d", time.localtime(notes[0].at)))
    assert "_Tuesday" not in notes[0].text            # the date line is not repeated
    windows = [u for u in units if ":t" in u.id]
    assert len(windows) > 3 and all(u.kind == "meeting" for u in units)
    assert all(len(u.text) < meetings.CHUNK_CHARS + 200 for u in windows)
    # each window is dated where in the call it starts
    assert windows[1].at > windows[0].at and windows[0].at == notes[0].at
    assert all(u.thread == "meeting:2026-12-01-1000" for u in units)


def test_the_clean_transcript_wins_and_an_empty_folder_is_nothing(tmp_path):
    d = meeting(tmp_path, "a", transcript="[00:01] me: raw words", clean="[00:01] me: tidy words")
    texts = " ".join(u.text for u in meetings.units_for(d))
    assert "tidy words" in texts and "raw words" not in texts
    assert meetings.units_for(meeting(tmp_path, "b")) == []


def test_catch_up_indexes_rereads_on_change_and_forgets_a_deleted_meeting(tmp_path):
    root = tmp_path / "meetings"
    d = meeting(root, "2026-12-01-1000", summary=SUMMARY, transcript=LINES)
    ix = index.Index(tmp_path / "i.sqlite")
    s = meetings.catch_up(ix, root)
    assert s["meetings"] == 1 and s["meeting_units"] > 3
    assert meetings.catch_up(ix, root)["meetings"] == 0          # nothing changed
    hit = ix.search("Pro plan price Dana", now=time.time())[0]
    assert hit.kind == "meeting" and "$14" in hit.text
    # the notes are rewritten: read again, the old words gone
    (d / "summary.md").write_text(SUMMARY.replace("$14", "$16"))
    os.utime(d / "summary.md", (time.time() + 5, time.time() + 5))
    assert meetings.catch_up(ix, root)["meetings"] == 1
    assert "$16" in ix.search("Pro plan price Dana", now=time.time())[0].text
    assert not any("$14" in h.text for h in ix.search("Pro plan price", now=time.time()))
    # deleted from the disk: gone from recall, words and all
    for f in d.iterdir():
        f.unlink()
    d.rmdir()
    assert meetings.catch_up(ix, root)["meetings_gone"] == 1
    assert ix.search("Pro plan price Dana", now=time.time()) == []
    assert not [f for f in ix.fed_ids() if f.startswith("meeting:")]
    raw = (tmp_path / "i.sqlite").read_bytes() + (
        (tmp_path / "i.sqlite-wal").read_bytes() if (tmp_path / "i.sqlite-wal").exists() else b"")
    assert b"$16 a month" not in raw


def test_a_long_history_is_spread_over_passes_newest_first(tmp_path):
    root = tmp_path / "meetings"
    for n in range(5):
        meeting(root, "2026-12-0%d-1000" % (n + 1), summary=SUMMARY)
    ix = index.Index(tmp_path / "i.sqlite")
    s = meetings.catch_up(ix, root, per_pass=2)
    assert s["meetings"] == 2 and s["meetings_deferred"] == 3
    assert ix.threads("meeting:") == {"meeting:2026-12-05-1000", "meeting:2026-12-04-1000"}
    meetings.catch_up(ix, root, per_pass=2)
    meetings.catch_up(ix, root, per_pass=2)
    assert len(ix.threads("meeting:")) == 5


def test_no_meetings_folder_is_no_meetings(tmp_path):
    ix = index.Index(tmp_path / "i.sqlite")
    assert meetings.catch_up(ix, tmp_path / "absent")["meetings"] == 0
    assert meetings.catch_up(ix, None)["meetings"] == 0


def test_the_automatic_block_and_the_service_read_meetings(tmp_path):
    root = tmp_path / "meetings"
    meeting(root, "2026-12-01-1000", summary=SUMMARY)
    svc = service.Service(tmp_path / "i.sqlite", records=lambda: [], key_for=lambda t: None,
                          read_turn=lambda b, k: None, meetings=root)
    svc.step()
    block = svc.block("what did Dana say about the Pro plan price?")
    assert "Pricing review with Dana" in block and "$14" in block
    # recall off takes meetings with it
    svc._enabled = lambda: False
    svc.step()
    assert svc.index.count() == 0
    svc.stop()


def test_only_meetings_the_person_let_reach_their_ai(tmp_path):
    root = tmp_path / "meetings"
    meeting(root, "kept", summary=SUMMARY)
    meeting(root, "never-summarised", summary=SUMMARY.replace("Dana", "Okafor"),
            meta={"summarised": False})
    meeting(root, "still-recording", transcript="[00:01] them: Okafor on the line",
            meta={"incomplete": True})
    ix = index.Index(tmp_path / "i.sqlite")
    meetings.catch_up(ix, root)
    assert ix.threads("meeting:") == {"meeting:kept"}
    # "Summarise with your AI" turned off: every meeting leaves, off the disk
    (tmp_path / "config.json").write_text(json.dumps({"meetingSummarise": False}))
    assert meetings.catch_up(ix, root)["meetings_gone"] == 1
    assert ix.threads("meeting:") == set() and ix.fed_ids() == set()
    # a config that cannot be read is off
    (tmp_path / "config.json").write_text("{not json")
    assert meetings.catch_up(ix, root)["meetings"] == 0
    # back on: read again
    (tmp_path / "config.json").write_text(json.dumps({"meetingSummarise": True}))
    assert meetings.catch_up(ix, root)["meetings"] == 1


def test_a_restored_meeting_comes_back_and_marks_do_not_pile_up(tmp_path):
    import shutil
    root = tmp_path / "meetings"
    d = meeting(root, "2026-12-01-1000", summary=SUMMARY)
    ix = index.Index(tmp_path / "i.sqlite")
    meetings.catch_up(ix, root)
    shutil.copytree(d, tmp_path / "trash", copy_function=shutil.copy2)
    shutil.rmtree(d)
    meetings.catch_up(ix, root)
    shutil.copytree(tmp_path / "trash", d, copy_function=shutil.copy2)
    assert meetings.catch_up(ix, root)["meetings"] == 1
    for n in range(3):
        with open(d / "summary.md", "a") as f:
            f.write("more %d\n" % n)
        os.utime(d / "summary.md", (time.time() + 10 * (n + 1),) * 2)
        meetings.catch_up(ix, root)
    assert len([f for f in ix.fed_ids() if f.startswith("meeting:")]) == 1


def test_a_long_monologue_is_kept_whole_in_pieces():
    line = "[00:01] them: " + "word " * 1500
    pieces = meetings._windows([line, "[05:00] me: after"], meetings.CHUNK_CHARS)
    assert "".join(p for _, p in pieces).count("word") == 1500
    assert all(len(p) <= meetings.CHUNK_CHARS + 50 for _, p in pieces)
