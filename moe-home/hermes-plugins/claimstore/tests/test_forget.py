"""forget.py: deleting, on the person's word, chats, facts, meetings or
everything (docs/FORGET.md).

Falsifiers, each turning a test here red:
- delete without asking, or on any answer but the card's yes;
- a card that does not name every item it deletes;
- a fact learned in a deleted chat surviving the chat;
- Hermes's copy of the chat (its session, the Claude Code transcript)
  surviving it;
- an unknown id half-honoured instead of refused.
"""

from __future__ import annotations

import json
import uuid

import pytest

from claimstore import cli, forget, projection
from claimstore.store import ClaimStore

CHAT_A = "11111111-1111-4111-8111-111111111111"
CHAT_B = "22222222-2222-4222-8222-222222222222"


@pytest.fixture(autouse=True)
def no_real_moe_home(tmp_path, monkeypatch):
    """Nothing here may touch the person's own Moe home."""
    monkeypatch.setenv("MOE_HOME", str(tmp_path / "moe"))


@pytest.fixture
def store(hermes_home, ledger_dir, memory_key, monkeypatch):
    monkeypatch.setattr("claimstore._config", lambda: {"ledger_dir": str(ledger_dir)})
    s = ClaimStore(ledger_dir, device="mac-9f3c1a2b", state_dir=hermes_home, key=memory_key)
    s.assert_claim("user", "Likes big coffees", source="moe:turn", session="sess-a")
    s.assert_claim("user", "Budget is 15 a day in Chambery", source="moe:turn", session="sess-b")
    s.assert_claim("user", "Name: Alex Doe", source="hermes:assistant_tool")
    projection.project_all(s, ["memory", "user"])
    return s


@pytest.fixture
def moe(tmp_path, monkeypatch):
    home = tmp_path / "moe"
    conv = home / "conversations"
    conv.mkdir(parents=True)
    for cid, when in ((CHAT_A, "2026-12-20T10:00:00Z"), (CHAT_B, "2026-12-24T10:00:00Z")):
        (conv / (cid + ".json")).write_text(json.dumps(
            {"id": cid, "startedAt": when, "updatedAt": when, "turns": [{}, {}]}))
    (conv / "titles.idx").write_text(json.dumps({CHAT_A: "Chambéry food budget", CHAT_B: "Rokid glasses"}))
    meet = home / "meetings" / "2026-12-10 standup"
    meet.mkdir(parents=True)
    (meet / "meeting.json").write_text(json.dumps({"title": "Stand-up: HIPAA", "startedAt": "2026-12-10T09:45:00Z"}))
    monkeypatch.setenv("MOE_HOME", str(home))
    return home


def live_texts(store):
    return [c.text for c in store.resolve("user").live]


def no_profile(argv):
    return "[]"


def test_find_changes_nothing_and_matches_titles_and_facts(store, moe):
    out = forget.find({"action": "find", "about": "Chambery budget"}, store=store, targets=["user"],
                      home=moe, profile_run=no_profile)
    assert [c["id"] for c in out["chats"]] == [CHAT_A]      # accents folded: "Chambéry"
    assert [f["text"] for f in out["facts"]] == ["Budget is 15 a day in Chambery"]
    out = forget.find({"action": "find", "about": "rokid"}, store=store, targets=["user"],
                      home=moe, profile_run=no_profile)
    assert [c["title"] for c in out["chats"]] == ["Rokid glasses"]
    assert len(live_texts(store)) == 3


def test_find_by_what_was_said_through_search(store, moe):
    class H:
        thread = CHAT_A
    out = forget.find({"action": "find", "about": "fig walnut"}, store=store, targets=["user"],
                      search=lambda q: [H(), H()], home=moe, profile_run=no_profile)
    assert out["chats"][0]["id"] == CHAT_A and out["chats"][0]["passages_matching"] == 2


def test_find_by_dates(store, moe):
    out = forget.find({"action": "find", "since": "2026-12-23"}, store=store, targets=["user"],
                      home=moe, profile_run=no_profile, )
    assert [c["id"] for c in out["chats"]] == [CHAT_B]


def test_find_needs_something_to_look_for(store, moe):
    assert "error" in forget.find({"action": "find"}, store=store, targets=["user"], home=moe)


def test_nothing_goes_without_memoes_yes(store, moe):
    fid = "claim:user:%s" % store.resolve("user").live[0].id
    for reply in (None, {"status": "declined", "confirmed": False}, {"status": "ok"},
                  {"status": "ok", "confirmed": "yes"}, {"status": "refused", "confirmed": True}):
        out = forget.delete({"facts": [fid]}, store=store, targets=["user"], home=moe,
                            profile_run=no_profile, app=lambda r, a=reply: a)
        assert out["deleted"] is False
    assert len(live_texts(store)) == 3


def test_memoe_is_handed_exactly_what_goes_and_facts_go_on_its_yes(store, moe):
    fid = "claim:user:%s" % next(c.id for c in store.resolve("user").live if c.text == "Likes big coffees")
    sent = []

    def app(request):
        sent.append(json.loads(request["value"]))
        return {"status": "ok", "confirmed": True, "chats": 1, "meetings": 0}

    out = forget.delete({"chats": [CHAT_B], "facts": [fid]}, store=store, targets=["user"],
                        home=moe, app=app, profile_run=no_profile)
    assert out["deleted"] is True and out["facts"] == 1 and out["chats"] == 1
    assert sent == [{"everything": False, "chats": [CHAT_B], "meetings": [], "all_chats": False,
                     "all_meetings": False, "facts": ["Likes big coffees"], "fact_count": 1, "messages": {}}]
    assert "Likes big coffees" not in live_texts(store)
    assert "Likes big coffees" not in (store.state_dir / "memories" / "USER.md").read_text()


def test_messages_are_found_and_asked_for_by_id(store, moe):
    conv = moe / "conversations" / (CHAT_A + ".json")
    obj = json.loads(conv.read_text())
    obj["turns"] = [{"id": "t1", "role": "you", "text": "my budget is 15 a day", "at": "2026-12-20T10:00:00Z"},
                    {"id": "t2", "role": "moe", "text": "Noted, fig and walnut it is", "at": "2026-12-20T10:00:05Z"},
                    {"id": "t3", "role": "you", "text": "what about trains", "at": "2026-12-20T10:01:00Z"}]
    conv.write_text(json.dumps(obj))
    out = forget.find({"about": "budget"}, store=store, targets=["user"], home=moe, profile_run=no_profile)
    assert [m["id"] for m in out["chats"][0]["messages"]] == ["t1"]

    class H:
        thread, text = CHAT_A, "… Noted, fig and walnut it is …"
    out = forget.find({"about": "figs"}, store=store, targets=["user"], home=moe, profile_run=no_profile,
                      search=lambda q: [H()])
    assert [m["id"] for m in out["chats"][0]["messages"]] == ["t2"]
    sent = []
    forget.delete({"messages": {CHAT_A: ["t1", "t2"]}}, store=store, targets=["user"], home=moe,
                  profile_run=no_profile, app=lambda r: sent.append(json.loads(r["value"])) or {"status": "declined"})
    assert sent[0]["messages"] == {CHAT_A: ["t1", "t2"]}
    assert "error" in forget.delete({"messages": {CHAT_A: ["t9"]}}, store=store, targets=["user"], home=moe,
                                    profile_run=no_profile, app=lambda r: pytest.fail("asked"))


def test_an_unknown_id_is_refused_whole(store, moe):
    out = forget.delete({"chats": [CHAT_A, str(uuid.uuid4())]}, store=store, targets=["user"], home=moe,
                        app=lambda r: pytest.fail("asked about a half-known request"),
                        profile_run=no_profile)
    assert "error" in out


def test_too_many_to_show_is_refused_not_cut(store, moe, monkeypatch):
    monkeypatch.setattr(forget, "MAX_LISTED", 1)
    out = forget.delete({"chats": [CHAT_A, CHAT_B]}, store=store, targets=["user"], home=moe,
                        app=lambda r: pytest.fail("asked"), profile_run=no_profile)
    assert "too many" in out["error"]


def test_everything_is_every_chat_and_fact_and_keeps_meetings_unless_said(store, moe, monkeypatch):
    sent, extra = [], []
    monkeypatch.setattr(forget, "forget_everything_else", lambda **kw: extra.append(kw) or {})
    out = forget.delete({"everything": True}, store=store, targets=["user"], home=moe, session="s-now",
                        app=lambda r: sent.append(json.loads(r["value"])) or {"status": "ok", "confirmed": True},
                        profile_run=no_profile)
    assert out["deleted"] and live_texts(store) == []
    assert sent[0]["all_chats"] is True and sent[0]["all_meetings"] is False and sent[0]["fact_count"] == 3
    assert sent[0]["chats"] == [] and sent[0]["facts"] == []
    assert extra == [{"include_meetings": False, "keep_session": "s-now"}]


def test_profile_lines_are_facts_too(store, moe):
    calls = []

    def run(argv):
        calls.append(argv[2:])
        if argv[2] == "list":
            return json.dumps([{"id": "abc123", "file": "people", "text": "Dani is a sister"}])
        return json.dumps({"ok": True})
    (moe / "learn").mkdir()
    (moe / "learn" / "profile.py").write_text("")
    out = forget.find({"about": "dani"}, store=store, targets=["user"], home=moe, profile_run=run)
    assert out["facts"] == [{"id": "profile:abc123", "text": "Dani is a sister"}]
    done = forget.delete({"facts": ["profile:abc123"]}, store=store, targets=["user"], home=moe,
                         app=lambda r: {"status": "ok", "confirmed": True}, profile_run=run)
    assert done["facts"] == 1 and ["delete", "abc123", "--json"] in calls


def test_facts_learned_in_a_session_go_with_it(store):
    assert forget.learned_in(store, ["sess-a"], ["user"]) == [
        ("user", next(c.id for c in store.resolve("user").live if c.text == "Likes big coffees"))]
    out = forget.forget_sessions(store, ["sess-a"], ["user"], run=lambda argv: 0)
    assert out["facts"] == 1 and out["sessions"] == 1
    assert sorted(live_texts(store)) == ["Budget is 15 a day in Chambery", "Name: Alex Doe"]


def hermes_db(home, rows):
    import sqlite3
    home.mkdir(parents=True, exist_ok=True)
    con = sqlite3.connect(str(home / "state.db"))
    con.execute("CREATE TABLE sessions (id TEXT PRIMARY KEY, parent_session_id TEXT, end_reason TEXT)")
    con.execute("CREATE TABLE messages (id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT)")
    con.execute("CREATE TABLE state_meta (key TEXT PRIMARY KEY, value TEXT)")
    for r in rows:
        con.execute("INSERT INTO sessions VALUES (?,?,?)", r)
    con.commit()
    return con


def fake_hermes(con, refuse=()):
    """`hermes sessions delete`: 0 and the row gone, or 1 (busy) and kept."""
    def run(argv):
        sid = argv[-1]
        if sid in refuse:
            return 1
        con.execute("DELETE FROM sessions WHERE id = ?", (sid,))
        con.commit()
        return 0
    return run


def test_hermes_copy_and_everything_beside_it_go(tmp_path, monkeypatch):
    home = tmp_path / "hermes"
    monkeypatch.setenv("HERMES_HOME", str(home))
    sid = "20261225_101849_abcd"
    con = hermes_db(home, [(sid, None, None)])
    cid = forget.claude_session_ids(sid, {})[0]
    proj = home / "claude-code" / "projects" / "-Users-x"
    (proj / cid / "subagents").mkdir(parents=True)
    (proj / (cid + ".jsonl")).write_text("{}")
    (proj / "other.jsonl").write_text("{}")
    (home / "claude-code" / "file-history" / cid).mkdir(parents=True)
    (home / "claude-code" / "hermes-sessions.json").write_text(json.dumps({sid: "mapped-1", "keep": "x"}))
    (proj / "mapped-1.jsonl").write_text("{}")
    import hashlib
    (home / "grounding").mkdir()
    g = home / "grounding" / (hashlib.sha256(sid.encode()).hexdigest()[:32] + ".json")
    g.write_text("{}")
    argvs = []
    run = fake_hermes(con)
    out = forget.delete_sessions([sid, "bad id; rm -rf /"], home=home, run=lambda a: argvs.append(a) or run(a))
    assert out["sessions"] == 1 and out["failed"] == [] and out["transcripts"] == 5
    assert argvs[0][-4:] == ["sessions", "delete", "--yes", sid] and len(argvs) == 1
    assert sorted(p.name for p in proj.iterdir()) == ["other.jsonl"]
    assert not g.exists() and not (home / "claude-code" / "file-history" / cid).exists()
    assert json.loads((home / "claude-code" / "hermes-sessions.json").read_text()) == {"keep": "x"}
    assert forget.is_forgotten(sid)


def test_busy_is_not_gone_and_gone_is_not_asked(tmp_path, monkeypatch):
    home = tmp_path / "hermes"
    monkeypatch.setenv("HERMES_HOME", str(home))
    con = hermes_db(home, [("busy", None, None)])
    asked = []
    run = fake_hermes(con, refuse={"busy"})
    out = forget.delete_sessions(["busy", "never-there"], home=home, run=lambda a: asked.append(a[-1]) or run(a))
    assert out["failed"] == ["busy"] and asked == ["busy"]     # an absent id is never handed to Hermes
    assert not forget.is_forgotten("busy")


def test_a_compressed_conversation_goes_whole(tmp_path, monkeypatch):
    home = tmp_path / "hermes"
    monkeypatch.setenv("HERMES_HOME", str(home))
    con = hermes_db(home, [("root", None, "compression"), ("mid", "root", "compression"),
                           ("tip", "mid", None), ("branch", "tip", None)])
    asked = []
    run = fake_hermes(con)
    out = forget.delete_sessions(["mid"], home=home, run=lambda a: asked.append(a[-1]) or run(a))
    assert sorted(asked) == ["mid", "root", "tip"] and out["sessions"] == 3
    assert [r[0] for r in con.execute("SELECT id FROM sessions")] == ["branch"]


def test_what_was_drawn_from_a_session_goes_with_it(tmp_path, monkeypatch):
    home, moe = tmp_path / "hermes", tmp_path / "moe"
    monkeypatch.setenv("HERMES_HOME", str(home))
    con = hermes_db(home, [("s1", None, None), ("s2", None, None)])
    con.execute("INSERT INTO messages VALUES (1, 's1', 'assistant', 'Your budget is fifteen a day.')")
    for k, reply in (("a", "Your budget is fifteen a day."), ("b", "Something else entirely.")):
        con.execute("INSERT INTO state_meta VALUES (?, ?)", (forget.ADMISSION_PREFIX + k,
                    json.dumps({"result": {"final_response": reply}, "usage": {}})))
    con.commit()
    (moe / "feed").mkdir(parents=True)
    (moe / "feed" / "moe_chats.jsonl").write_text(
        json.dumps({"id": "chat:1", "thread": "chat:s1"}) + "\n" + json.dumps({"id": "chat:2", "thread": "chat:s2"}) + "\n")
    (moe / "proactive").mkdir()
    (moe / "proactive" / "promises.json").write_text(json.dumps(
        {"prm_a": {"thread": "chat:s1", "source": "moe/chats"}, "prm_b": {"thread": "x@s.whatsapp.net"}}))
    monkeypatch.setenv("MOE_HOME", str(moe))
    out = forget.delete_sessions(["s1"], home=home, run=fake_hermes(con))
    assert out["replies"] == 1 and out["feed"] == 1 and out["noticed"] == 1 and out.get("compacted")
    assert [r[0] for r in con.execute("SELECT key FROM state_meta")] == [forget.ADMISSION_PREFIX + "b"]
    assert "chat:s1" not in (moe / "feed" / "moe_chats.jsonl").read_text()
    assert list(json.loads((moe / "proactive" / "promises.json").read_text())) == ["prm_b"]


def test_cli_forget_sessions(store, capsys, monkeypatch):
    monkeypatch.setattr(forget, "delete_sessions", lambda sids, home=None, run=None:
                        {"sessions": len(sids), "transcripts": 0, "failed": []})
    assert cli.main(["forget-sessions", "sess-b", "--json"], store=store) == 0
    out = json.loads(capsys.readouterr().out.strip().splitlines()[-1])
    assert out == {"sessions": 1, "transcripts": 0, "failed": [], "facts": 1, "ok": True}
    assert "Budget is 15 a day in Chambery" not in live_texts(store)


def test_a_learned_fact_carries_its_session_and_a_hand_written_one_does_not(store):
    bodies = [r["body"] for r in store.records() if r.get("body", {}).get("op") == "assert"]
    assert {b.get("session") for b in bodies} == {"sess-a", "sess-b", None}


def test_a_fact_said_again_elsewhere_outlives_one_chat(store):
    store.assert_claim("user", "Likes big coffees", source="moe:turn", session="sess-c")
    assert forget.learned_in(store, ["sess-a"], ["user"]) == []
    assert len(forget.learned_in(store, ["sess-a", "sess-c"], ["user"])) == 1


def test_a_deleted_chat_teaches_nothing_afterwards(store, tmp_path, monkeypatch):
    from claimstore import learn_turn
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    forget.remember_forgotten(["gone"])
    called = []
    out = learn_turn.learn(store, "I moved to Lyon last week and love it there", "Great!", known=[],
                           call=lambda m: called.append(m) or "[]", session="gone")
    assert out == [] and called == []


def test_a_rewritten_chat_keeps_what_it_taught(store, monkeypatch):
    monkeypatch.setattr(forget, "delete_sessions", lambda sids, home=None, run=None:
                        {"sessions": len(sids), "transcripts": 0, "failed": []})
    out = forget.forget_sessions(store, ["sess-a"], ["user"], keep_facts=True)
    assert out["facts"] == 0 and "Likes big coffees" in live_texts(store)


def test_a_failed_request_dump_and_tab_notes_go_with_their_session(tmp_path, monkeypatch):
    home = tmp_path / "hermes"
    monkeypatch.setenv("HERMES_HOME", str(home))
    sid = "20261225_101849_abcd"
    con = hermes_db(home, [(sid, None, None)])
    (home / "sessions").mkdir()
    mine = home / "sessions" / ("request_dump_%s_20261225_101900_1.json" % sid)
    longer = home / "sessions" / ("request_dump_%s_x_20261225_101900_1.json" % sid)   # another session's
    for f in (mine, longer):
        f.write_text("{}")
    (home / "cache" / "browser-use").mkdir(parents=True)
    tab = home / "cache" / "browser-use" / ("current-tab-%s.json" % sid)
    tab.write_text("{}")
    forget.delete_sessions([sid], home=home, run=fake_hermes(con))
    assert not mine.exists() and not tab.exists() and longer.exists()


def test_a_deleted_sessions_system_prompt_goes_and_a_live_ones_stays(tmp_path):
    import sqlite3
    home = tmp_path / "hermes"
    home.mkdir()
    con = sqlite3.connect(str(home / "state.db"))
    con.execute("CREATE TABLE sessions (id TEXT PRIMARY KEY, system_prompt_hash TEXT)")
    con.execute("CREATE TABLE system_prompts (hash TEXT PRIMARY KEY, prompt TEXT)")
    con.execute("INSERT INTO sessions VALUES ('live', 'h1')")
    con.executemany("INSERT INTO system_prompts VALUES (?, ?)", [("h1", "kept"), ("h2", "was the deleted one")])
    con.commit()
    out = forget.scrub_sessions(["gone"], set(), home=home, moe=tmp_path / "moe")
    assert out["prompts"] == 1
    assert [r[0] for r in con.execute("SELECT hash FROM system_prompts")] == ["h1"]


def test_everything_clears_what_hermes_tools_kept_but_not_sign_ins(tmp_path):
    import sqlite3
    home, moe = tmp_path / "hermes", tmp_path / "moe"
    files = ["cache/delegation/live/d1/task-0.log", "cache/documents/native-inputs/a/b.jpg",
             "cache/computer_use/elements_1.json", "cache/images/api_1.jpg", "cron/output/job/1.md",
             "sessions/request_dump_s1_20261201_000000_1.json",
             "browser-profile/chrome/Default/History", "browser-profile/chrome/Default/Cache/x"]
    keep = ["browser-profile/chrome/Default/Cookies", "sessions/sessions.json", "cron/jobs.json"]
    for f in files + keep:
        (home / f).parent.mkdir(parents=True, exist_ok=True)
        (home / f).write_text("x")
    con = sqlite3.connect(str(home / "response_store.db"))
    con.execute("CREATE TABLE responses (response_id TEXT PRIMARY KEY, data TEXT, accessed_at REAL)")
    con.execute("INSERT INTO responses VALUES ('r', 'a whole exchange', 0)")
    con.commit(); con.close()
    out = forget.forget_everything_else(home=home, moe=moe)
    assert [f for f in files if (home / f).exists()] == []
    assert all((home / f).exists() for f in keep)
    assert out["responses"] == 1


def test_this_chat_is_the_one_the_turn_is_on(store, moe):
    """"Delete what we just talked about": find chat=this lists the chat the
    app says this turn is on — and only when the session is this one."""
    turns = [{"id": "T1", "role": "you", "text": "my budget is 15 a day"},
             {"id": "T2", "role": "moe", "text": "Noted the budget."},
             {"id": "T3", "role": "you", "text": "and I like figs"}]
    (moe / "conversations" / (CHAT_B + ".json")).write_text(json.dumps(
        {"id": CHAT_B, "startedAt": "2026-12-24T10:00:00Z", "updatedAt": "2026-12-24T10:00:00Z", "turns": turns}))
    (moe / "turns").mkdir()
    (moe / "turns" / "inflight.json").write_text(json.dumps({"thread": CHAT_B, "sessionID": "sess-now",
                                                             "text": "delete this", "startedAt": 0}))
    out = forget.find({"action": "find", "chat": "this"}, store=store, targets=["user"], home=moe,
                      profile_run=no_profile, session="sess-now")
    assert [c["id"] for c in out["chats"]] == [CHAT_B] and out["chats"][0]["this_chat"]
    assert [m["id"] for m in out["chats"][0]["messages"]] == ["T1", "T2", "T3"]
    out = forget.find({"action": "find", "chat": "this", "about": "budget", "kinds": ["chats"]},
                      store=store, targets=["user"], home=moe, session="sess-now")
    assert [m["id"] for m in out["chats"][0]["messages"]] == ["T1", "T2"]
    # Another turn's record is not this one.
    assert "error" in forget.find({"action": "find", "chat": "this"}, store=store, targets=["user"],
                                  home=moe, session="sess-other")


def test_the_registry_handler_finds_this_chat_with_no_session_given(store, moe, monkeypatch):
    """Under claude-code Hermes passes no session: the person's turn in
    flight says which chat "this" is."""
    turns = [{"id": "T1", "role": "you", "text": "hello"}]
    (moe / "conversations" / (CHAT_A + ".json")).write_text(json.dumps(
        {"id": CHAT_A, "startedAt": "2026-12-20T10:00:00Z", "updatedAt": "2026-12-20T10:00:00Z", "turns": turns}))
    (moe / "turns").mkdir()
    (moe / "turns" / "inflight.json").write_text(json.dumps({"thread": CHAT_A, "sessionID": "s-now"}))
    monkeypatch.setattr("claimstore.cli.open_store", lambda: store)
    out = json.loads(forget.tool_handler({"action": "find", "chat": "this", "kinds": ["chats"]}))
    assert [c["id"] for c in out["chats"]] == [CHAT_A]
    import os, time
    old = time.time() - forget.TURN_FRESH - 5
    os.utime(moe / "turns" / "inflight.json", (old, old))
    assert "error" in json.loads(forget.tool_handler({"action": "find", "chat": "this"}))


SAID = "I would like to talk through the reply to the host about the flat in Chambery and the deposit"
REPLY = "Here is a calmer draft for the host that keeps the deposit question separate from the rest of it"


def content_db(home, sid="20261226_080000_aaaa"):
    import sqlite3
    home.mkdir(parents=True, exist_ok=True)
    con = sqlite3.connect(str(home / "state.db"))
    con.execute("CREATE TABLE sessions (id TEXT PRIMARY KEY, parent_session_id TEXT, end_reason TEXT, started_at REAL)")
    con.execute("CREATE TABLE messages (id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT, tool_calls TEXT)")
    con.execute("CREATE TABLE state_meta (key TEXT PRIMARY KEY, value TEXT)")
    con.execute("INSERT INTO sessions VALUES (?, NULL, NULL, ?)", (sid, 1798200000.0))
    con.executemany("INSERT INTO messages (session_id, role, content, tool_calls) VALUES (?,?,?,?)", [
        (sid, "user", SAID, None), (sid, "assistant", REPLY,
                                    json.dumps([{"function": {"arguments": '{"url": "https://www.example-host.org/help/"}'}}]))])
    con.commit()
    return con, sid


def test_copies_named_by_keys_that_do_not_derive_from_the_session_are_found_by_content(tmp_path, monkeypatch):
    """Under claude-code: grounding is keyed "cc:<random>", the CLI transcript
    has its own uuid — measured on the owner's Mac 2026-12-26, both survived."""
    home, moe = tmp_path / "hermes", tmp_path / "moe"
    monkeypatch.setenv("HERMES_HOME", str(home))
    con, sid = content_db(home)
    (home / "grounding").mkdir()
    g = home / "grounding" / "c3307794d78b25237cbbbedb673ee0c9.json"
    g.write_text(json.dumps({"words": [SAID], "replies": []}))
    other = home / "grounding" / "0000.json"
    other.write_text(json.dumps({"words": ["something else entirely, nothing to do with that chat"]}))
    proj = home / "claude-code" / "projects" / "-ws"
    proj.mkdir(parents=True)
    t = proj / "9c8894c5-455a-5590-a2fd-8c90b0cd4e42.jsonl"
    t.write_text(json.dumps({"message": {"content": REPLY}}) + "\n")
    live = proj / "11111111-2222-3333-4444-555555555555.jsonl"
    live.write_text(json.dumps({"message": {"content": REPLY}}) + "\n")
    web = home / "cache" / "web"
    web.mkdir(parents=True)
    (web / "page.md").write_text("page")
    (web / "keep.md").write_text("page")
    (web / "extract-index.json").write_text(json.dumps({
        "a": {"url": "http://example-host.org/help#top", "file": "page.md"},
        "b": {"url": "https://other.org/", "file": "keep.md"}}))
    (home / "logs").mkdir()
    log = home / "logs" / "agent.log"
    log.write_text("fine line\nfetched https://example-host.org/help now\nanother fine line\n")
    (moe / "logs").mkdir(parents=True)
    mlog = moe / "logs" / "moe.log"
    mlog.write_text("ok\n[t] \u2190 " + REPLY + "\n")
    inode = log.stat().st_ino
    monkeypatch.setattr(forget, "running_cids", lambda: {"11111111-2222-3333-4444-555555555555"})
    monkeypatch.setenv("MOE_HOME", str(moe))
    out = forget.delete_sessions([sid], home=home, run=fake_hermes(con))
    assert not g.exists() and other.exists()
    assert not t.exists() and live.exists(), "a running claude's transcript is never touched"
    assert not (web / "page.md").exists() and (web / "keep.md").exists()
    assert list(json.loads((web / "extract-index.json").read_text())) == ["b"]
    assert log.read_text() == "fine line\nanother fine line\n" and log.stat().st_ino == inode
    assert mlog.read_text() == "ok\n"
    assert out["grounding"] == 1 and out["transcripts_found"] == 1 and out["pages"] == 1


def test_short_common_words_never_match_on_their_own(tmp_path):
    home = tmp_path / "hermes"
    (home / "grounding").mkdir(parents=True)
    g = home / "grounding" / "x.json"
    g.write_text(json.dumps({"words": ["ok thanks"]}))
    forget.scrub_by_content(["ok thanks"], [], home=home, moe=tmp_path / "moe", running=lambda: set())
    assert g.exists()
