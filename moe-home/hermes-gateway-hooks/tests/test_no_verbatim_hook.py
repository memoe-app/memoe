"""The no-verbatim hook: a Slack turn's words are gone after the reply, a
Telegram turn's are untouched, and everything that lets a reply thread stays.

The fixtures are built in the shape that was READ, not imagined: the
``messages``/``sessions``/``delivery_obligations`` DDL and the two FTS
triggers below are ``.schema`` from ``~/.hermes/state.db`` (schema_version
30, 2026-09-15, read-only), trimmed only of columns and triggers this hook
never touches; the jsonl lines are the key sets measured over 121 transcripts
the same day. No sentence in this file is anything anyone ever said in Slack.
"""

import asyncio
import importlib.util
import json
import os
import shutil
import sqlite3
import tempfile
import unittest
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
HANDLER = os.path.join(os.path.dirname(HERE), "moe-no-verbatim", "handler.py")

# ---- state.db, as read ------------------------------------------------------
SCHEMA = """
CREATE TABLE state_meta (key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE sessions (
    id TEXT PRIMARY KEY,
    source TEXT NOT NULL,
    user_id TEXT,
    session_key TEXT,
    chat_id TEXT,
    chat_type TEXT,
    thread_id TEXT,
    display_name TEXT,
    origin_json TEXT,
    model_config TEXT,
    parent_session_id TEXT,
    started_at REAL NOT NULL,
    title TEXT,
    title_source TEXT,
    last_activity_description TEXT
);
CREATE UNIQUE INDEX idx_sessions_title_unique ON sessions(title) WHERE title IS NOT NULL;
CREATE TABLE messages (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    session_id TEXT NOT NULL REFERENCES sessions(id),
    role TEXT NOT NULL,
    content TEXT,
    tool_call_id TEXT,
    tool_calls TEXT,
    tool_name TEXT,
    timestamp REAL NOT NULL,
    reasoning TEXT,
    reasoning_content TEXT,
    reasoning_details TEXT,
    platform_message_id TEXT,
    active INTEGER NOT NULL DEFAULT 1,
    compacted INTEGER NOT NULL DEFAULT 0,
    api_content TEXT
);
CREATE VIRTUAL TABLE messages_fts USING fts5(
    content, tool_name, tool_calls, content='messages', content_rowid='id');
CREATE TRIGGER messages_fts_insert AFTER INSERT ON messages
WHEN (new.id > COALESCE((SELECT CAST(value AS INTEGER) FROM state_meta
                         WHERE key = 'fts_rebuild_high_water'), -1)
   OR new.id <= COALESCE((SELECT CAST(value AS INTEGER) FROM state_meta
                          WHERE key = 'fts_rebuild_progress'), -1))
BEGIN
    INSERT INTO messages_fts(rowid, content, tool_name, tool_calls)
    VALUES (new.id, new.content, new.tool_name, new.tool_calls);
END;
CREATE TRIGGER messages_fts_update
AFTER UPDATE OF content, tool_name, tool_calls, role ON messages
WHEN (old.content IS NOT new.content
    OR old.tool_name IS NOT new.tool_name
    OR old.tool_calls IS NOT new.tool_calls
    OR old.role IS NOT new.role)
   AND (old.id > COALESCE((SELECT CAST(value AS INTEGER) FROM state_meta
                           WHERE key = 'fts_rebuild_high_water'), -1)
     OR old.id <= COALESCE((SELECT CAST(value AS INTEGER) FROM state_meta
                            WHERE key = 'fts_rebuild_progress'), -1))
BEGIN
    INSERT INTO messages_fts(messages_fts, rowid, content, tool_name, tool_calls)
    VALUES ('delete', old.id, old.content, old.tool_name, old.tool_calls);
    INSERT INTO messages_fts(rowid, content, tool_name, tool_calls)
    VALUES (new.id, new.content, new.tool_name, new.tool_calls);
END;
CREATE VIEW messages_fts_trigram_src AS
    SELECT m.id, m.role, m.content, m.tool_name
    FROM messages AS m
    JOIN sessions AS s ON s.id = m.session_id
    WHERE m.role <> 'tool' AND s.source NOT IN ('cron', 'subagent')
      AND json_extract(COALESCE(s.model_config, '{}'), '$._delegate_from') IS NULL;
CREATE VIRTUAL TABLE messages_fts_trigram USING fts5(
    content, tool_name, content='messages_fts_trigram_src', content_rowid='id',
    tokenize='trigram');
CREATE TRIGGER messages_fts_trigram_insert AFTER INSERT ON messages
WHEN new.role <> 'tool'
BEGIN
    INSERT INTO messages_fts_trigram(rowid, content, tool_name)
    VALUES (new.id, new.content, new.tool_name);
END;
CREATE TRIGGER messages_fts_trigram_update
AFTER UPDATE OF content, tool_name, role ON messages
WHEN (old.content IS NOT new.content OR old.tool_name IS NOT new.tool_name OR old.role IS NOT new.role)
BEGIN
    INSERT INTO messages_fts_trigram(messages_fts_trigram, rowid, content, tool_name)
    SELECT 'delete', old.id, old.content, old.tool_name WHERE old.role <> 'tool';
    INSERT INTO messages_fts_trigram(rowid, content, tool_name)
    SELECT new.id, new.content, new.tool_name WHERE new.role <> 'tool';
END;
CREATE TABLE delivery_obligations (
    obligation_id TEXT PRIMARY KEY,
    session_key TEXT NOT NULL,
    platform TEXT NOT NULL,
    chat_id TEXT NOT NULL,
    thread_id TEXT,
    content TEXT NOT NULL,
    state TEXT NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL,
    adapter_profile TEXT
);
CREATE TABLE gateway_routing (
    scope TEXT NOT NULL DEFAULT '', session_key TEXT NOT NULL, entry_json TEXT NOT NULL,
    updated_at REAL NOT NULL, PRIMARY KEY (scope, session_key)
);
CREATE TABLE session_admissions (admission_id TEXT, target_session_id TEXT, status TEXT);
"""

SLACK_SID = "6b1f2a3c-0000-4000-8000-00000000s1ac"
TG_SID = "9d8e7f60-0000-4000-8000-0000000te1eg"
SLACK_KEY = "agent:main:slack:group:C0ABCDEF:1700000000.000100"
TG_KEY = "agent:main:telegram:dm:5550001107"

# Invented. Distinctive so a search for them is a real search.
SLACK_ASK = "move the Berlin quarterly review to Thursday and tell Priya"
SLACK_REPLY = "Done: the Berlin review is Thursday at 10, and Priya has the invite."
SLACK_THINK = "The Berlin review is on the shared calendar; I need to move it."
TG_ASK = "what is on my calendar tomorrow in Lisbon"
TG_REPLY = "Two things tomorrow in Lisbon: the dentist and the harbour walk."
TOOL_ARGS = json.dumps([{"id": "call_1", "function": {"name": "memory",
                        "arguments": json.dumps({"claim": "Berlin review moved to Thursday"})}}])
TOOL_RESULT = '{"ok": true, "claim_id": "clm_42"}'
NS = uuid.UUID("6f1c0d2e-7b3a-4c8e-9a5d-2f4b8c1e7d90")


def load():
    spec = importlib.util.spec_from_file_location("moe_no_verbatim_test", HANDLER)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def seed_store(path):
    con = sqlite3.connect(path)
    con.executescript(SCHEMA)
    for sid, src, key, chat, thread, title, tsrc in (
        (SLACK_SID, "slack", SLACK_KEY, "C0ABCDEF", "1700000000.000100", "Berlin review to Thursday", "llm"),
        (TG_SID, "telegram", TG_KEY, "5550001107", None, "Lisbon calendar", "llm"),
    ):
        con.execute("INSERT INTO sessions(id, source, user_id, session_key, chat_id, chat_type, thread_id,"
                    " started_at, title, title_source) VALUES (?,?,?,?,?,?,?,?,?,?)",
                    (sid, src, "U1", key, chat, "group" if thread else "dm", thread, 1.0, title, tsrc))
    rows = [
        (SLACK_SID, "session_meta", json.dumps({"platform": "slack", "model": "m"}), None, None, 1.0, None),
        (SLACK_SID, "user", SLACK_ASK, None, None, 2.0, "1700000000.000200"),
        (SLACK_SID, "assistant", None, TOOL_ARGS, None, 3.0, None),
        (SLACK_SID, "tool", TOOL_RESULT, None, "memory", 4.0, None),
        (SLACK_SID, "assistant", SLACK_REPLY, None, None, 5.0, None),
        (TG_SID, "user", TG_ASK, None, None, 2.0, "4411"),
        (TG_SID, "assistant", TG_REPLY, None, None, 3.0, None),
    ]
    for sid, role, content, calls, tool_name, ts, pmid in rows:
        con.execute("INSERT INTO messages(session_id, role, content, tool_calls, tool_name, timestamp,"
                    " platform_message_id, reasoning) VALUES (?,?,?,?,?,?,?,?)",
                    (sid, role, content, calls, tool_name, ts, pmid,
                     SLACK_THINK if (sid == SLACK_SID and role == "assistant" and content) else None))
    for oid, key, plat, chat, content, state in (
        ("ob-slack-1", SLACK_KEY, "slack", "C0ABCDEF", SLACK_REPLY, "delivered"),
        # Another conversation's: one owed in this one holds its words (RecoveryTest).
        ("ob-slack-2", SLACK_KEY + ":other", "slack", "C0ABCDEF", "a reply still waiting to be sent", "pending"),
        ("ob-tg-1", TG_KEY, "telegram", "5550001107", TG_REPLY, "delivered"),
    ):
        con.execute("INSERT INTO delivery_obligations(obligation_id, session_key, platform, chat_id,"
                    " content, state, created_at, updated_at, adapter_profile) VALUES (?,?,?,?,?,?,1,1,'default')",
                    (oid, key, plat, chat, content, state))
    for key, sid in ((SLACK_KEY, SLACK_SID), (TG_KEY, TG_SID)):
        con.execute("INSERT INTO gateway_routing(session_key, entry_json, updated_at) VALUES (?,?,1)",
                    (key, json.dumps({"session_key": key, "session_id": sid})))
    con.commit()
    con.close()


def _line(kind, sid, cid, **extra):
    base = {"type": kind, "sessionId": cid, "uuid": "u-%s-%s" % (kind, extra.pop("n", 0)),
            "parentUuid": None, "timestamp": "2026-09-15T10:00:00.000Z", "cwd": "/scratch",
            "isSidechain": False, "userType": "external", "version": "2.0.0", "gitBranch": "",
            "entrypoint": "cli"}
    base.update(extra)
    return base


def transcript_lines(sid, ask, reply, think):
    cid = str(uuid.uuid5(NS, "hermes:%s" % sid))
    return [
        _line("attachment", sid, cid, n=0, attachment={"type": "prompt_snapshot",
                                                       "systemPrompt": ["You are Moe."]}),
        _line("queue-operation", sid, cid, n=1, operation="enqueue"),
        _line("user", sid, cid, n=2, promptId="p1", permissionMode="default", promptSource="cli",
              message={"role": "user", "content": [{"type": "text", "text": ask}]}),
        _line("assistant", sid, cid, n=3, requestId="req_1",
              message={"role": "assistant", "id": "msg_1", "type": "message", "model": "m",
                       "content": [{"type": "thinking", "thinking": think, "signature": "sig=="}],
                       "stop_reason": None, "usage": {}}),
        _line("assistant", sid, cid, n=4, requestId="req_1",
              message={"role": "assistant", "id": "msg_1", "type": "message", "model": "m",
                       "content": [{"type": "tool_use", "id": "tu_1", "name": "mcp__hermes__memory",
                                    "input": {"claim": "Berlin review moved to Thursday"}}],
                       "stop_reason": "tool_use", "usage": {}}),
        _line("user", sid, cid, n=5, promptId="p1", sourceToolAssistantUUID="u-assistant-4",
              toolUseResult={"ok": True},
              message={"role": "user", "content": [{"type": "tool_result", "tool_use_id": "tu_1",
                                                    "content": TOOL_RESULT}]}),
        _line("assistant", sid, cid, n=6, requestId="req_2",
              message={"role": "assistant", "id": "msg_2", "type": "message", "model": "m",
                       "content": [{"type": "text", "text": reply}],
                       "stop_reason": "end_turn", "usage": {}}),
        _line("user", sid, cid, n=7, promptId="p2", permissionMode="default", promptSource="cli",
              message={"role": "user", "content": ask + " (again, as a plain string)"}),
        {"type": "last-prompt", "sessionId": cid, "leafUuid": "u-assistant-6", "lastPrompt": ask},
        {"type": "ai-title", "sessionId": cid, "aiTitle": "Berlin review to Thursday"},
    ]


def write_transcript(home, sid, lines):
    cid = str(uuid.uuid5(NS, "hermes:%s" % sid))
    d = os.path.join(home, "claude-code", "projects", "-scratch-claude-code-workspace")
    os.makedirs(d, exist_ok=True)
    p = os.path.join(d, cid + ".jsonl")
    with open(p, "w", encoding="utf-8") as f:
        for l in lines:
            f.write(json.dumps(l) + "\n")
    return p


SLACK_CTX = {"platform": "slack", "chat_type": "group", "chat_id": "C0ABCDEF",
             "thread_id": "1700000000.000100", "session_id": SLACK_SID,
             "message": SLACK_ASK, "response": SLACK_REPLY, "model": "m", "provider": "claude-code"}
TG_CTX = dict(SLACK_CTX, platform="telegram", chat_type="dm", chat_id="5550001107", thread_id="",
              session_id=TG_SID, message=TG_ASK, response=TG_REPLY)


class _Scratch(unittest.TestCase):
    """A scratch HERMES_HOME and MOE_HOME per test, seeded in the measured
    shapes; the helpers every test reads through."""

    def setUp(self):
        self._env = {k: os.environ.get(k) for k in ("HERMES_HOME", "MOE_HOME", "MOE_NO_VERBATIM_DELAYS",
                                                     "MOE_NO_VERBATIM_RETRY")}
        self.hermes = tempfile.mkdtemp(prefix="moe-no-verbatim-hermes-")
        self.moe = tempfile.mkdtemp(prefix="moe-no-verbatim-moe-")
        os.environ["HERMES_HOME"] = self.hermes
        os.environ["MOE_HOME"] = self.moe
        os.environ["MOE_NO_VERBATIM_DELAYS"] = ""      # deferred passes are opted into per test
        self.db = os.path.join(self.hermes, "state.db")
        seed_store(self.db)
        self.slack_jsonl = write_transcript(self.hermes, SLACK_SID,
                                            transcript_lines(SLACK_SID, SLACK_ASK, SLACK_REPLY, SLACK_THINK))
        self.tg_jsonl = write_transcript(self.hermes, TG_SID,
                                         transcript_lines(TG_SID, TG_ASK, TG_REPLY, "thinking about Lisbon"))
        self.mod = load()
        self.loop = asyncio.new_event_loop()

    def tearDown(self):
        for t in list(self.mod._pending):
            t.cancel()
        if self.mod._pending:
            self.loop.run_until_complete(asyncio.gather(*self.mod._pending, return_exceptions=True))
        self.loop.close()
        for k, v in self._env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        shutil.rmtree(self.hermes, ignore_errors=True)
        shutil.rmtree(self.moe, ignore_errors=True)

    # -- helpers --------------------------------------------------------------
    def go(self, coro):
        return self.loop.run_until_complete(coro)

    def settle(self):
        """The startup sweep and the deferred passes are background tasks;
        run the loop until every one of them has finished. Not the retry
        task: it lives as long as something is held."""
        while self.mod._pending - {self.mod._retry_task}:
            self.go(asyncio.gather(*(self.mod._pending - {self.mod._retry_task}), return_exceptions=True))

    def q(self, sql, *args):
        con = sqlite3.connect(self.db)
        try:
            return con.execute(sql, args).fetchall()
        finally:
            con.close()

    def rows(self, sid):
        return self.q("SELECT id, session_id, role, content, tool_call_id, tool_calls, tool_name, timestamp,"
                      " reasoning, reasoning_content, reasoning_details, platform_message_id, active,"
                      " compacted, api_content FROM messages WHERE session_id=? ORDER BY id", sid)

    def blob(self):
        return "\n".join(str(r) for r in self.q("SELECT content, reasoning, tool_calls FROM messages")) + \
            "\n".join(str(r) for r in self.q("SELECT title, last_activity_description FROM sessions")) + \
            "\n".join(str(r) for r in self.q("SELECT content FROM delivery_obligations WHERE state='delivered'"))

    def read(self, path):
        with open(path, encoding="utf-8") as f:
            return f.read()



class NoVerbatimHookTest(_Scratch):
    # -- the promise ----------------------------------------------------------
    def test_a_slack_turns_words_are_gone_after_the_reply(self):
        before = [json.loads(l) for l in self.read(self.slack_jsonl).splitlines()]
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        blob = self.blob()
        for words in (SLACK_ASK, SLACK_REPLY, SLACK_THINK, "Berlin review to Thursday"):
            self.assertNotIn(words, blob, "the store still holds the words: %r" % words)
        text = self.read(self.slack_jsonl)
        for words in (SLACK_ASK, SLACK_REPLY, SLACK_THINK, "again, as a plain string", "Berlin review to Thursday"):
            self.assertNotIn(words, text, "the transcript still holds the words: %r" % words)
        # The marker stands where the words were, in both places.
        marked = self.q("SELECT count(*) FROM messages WHERE session_id=? AND role IN ('user','assistant')"
                        " AND content=?", SLACK_SID, self.mod.MARKER)[0][0]
        self.assertEqual(marked, 2)
        self.assertIn(self.mod.MARKER, text)
        after = [json.loads(l) for l in text.splitlines()]
        self.assertEqual(len(after), len(before), "a transcript line was lost")
        for a, b in zip(after, before):
            self.assertEqual(a.get("uuid"), b.get("uuid"))
            self.assertEqual(a.get("parentUuid"), b.get("parentUuid"))
            self.assertEqual(a.get("sessionId"), b.get("sessionId"))
            self.assertEqual(a.get("type"), b.get("type"))

    def test_the_two_full_text_indexes_forget_the_words_too(self):
        """Two more copies the review did not list. A MATCH is the falsifier —
        not the trigger's existence. 'Priya' is in the words and nowhere else;
        'Berlin' is also in the claim Moe wrote (tool_calls is indexed too),
        and that is meant to stay findable."""
        self.assertEqual(self.q("SELECT count(*) FROM messages_fts WHERE messages_fts MATCH 'Priya'")[0][0], 2)
        self.assertGreater(self.q("SELECT count(*) FROM messages_fts_trigram WHERE messages_fts_trigram MATCH 'Priya'")[0][0], 0)
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        self.assertEqual(self.q("SELECT count(*) FROM messages_fts WHERE messages_fts MATCH 'Priya'")[0][0], 0)
        self.assertEqual(self.q("SELECT count(*) FROM messages_fts_trigram WHERE messages_fts_trigram MATCH 'Priya'")[0][0], 0)
        # What Moe did is still findable; Telegram's words still are too.
        self.assertEqual(self.q("SELECT count(*) FROM messages_fts WHERE messages_fts MATCH 'tool_calls:Berlin'")[0][0], 1)
        self.assertEqual(self.q("SELECT count(*) FROM messages_fts WHERE messages_fts MATCH 'Lisbon'")[0][0], 2)

    def test_a_telegram_turn_is_untouched(self):
        tg_before = self.rows(TG_SID)
        tg_session_before = self.q("SELECT * FROM sessions WHERE id=?", TG_SID)
        tg_ob_before = self.q("SELECT * FROM delivery_obligations WHERE obligation_id='ob-tg-1'")
        tg_jsonl_before = self.read(self.tg_jsonl)
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        self.go(self.mod.handle("agent:end", TG_CTX))
        self.go(self.mod.handle("gateway:startup", {}))
        self.settle()
        self.assertEqual(self.rows(TG_SID), tg_before)
        self.assertEqual(self.q("SELECT * FROM sessions WHERE id=?", TG_SID), tg_session_before)
        self.assertEqual(self.q("SELECT * FROM delivery_obligations WHERE obligation_id='ob-tg-1'"), tg_ob_before)
        self.assertEqual(self.read(self.tg_jsonl), tg_jsonl_before)

    def test_the_stores_own_word_is_the_guard_not_the_callers(self):
        """A context that says "slack" about a Telegram session changes
        nothing. The platform in the hook context is the gateway's claim; the
        session row's `source` is what the store recorded when it made it."""
        tg_before = self.rows(TG_SID)
        tg_jsonl_before = self.read(self.tg_jsonl)
        lying = dict(SLACK_CTX, session_id=TG_SID)
        self.go(self.mod.handle("agent:end", lying))
        self.assertEqual(self.rows(TG_SID), tg_before)
        self.assertEqual(self.read(self.tg_jsonl), tg_jsonl_before)
        self.assertFalse(os.path.exists(os.path.join(self.moe, "logs", "no-verbatim.jsonl")))

    # -- what survives --------------------------------------------------------
    def test_ids_and_threading_survive(self):
        before = self.rows(SLACK_SID)
        sess_before = self.q("SELECT id, source, user_id, session_key, chat_id, chat_type, thread_id"
                             " FROM sessions WHERE id=?", SLACK_SID)
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        after = self.rows(SLACK_SID)
        self.assertEqual(len(after), len(before))
        for a, b in zip(after, before):
            # id, session_id, role, tool_call_id, tool_calls, tool_name, timestamp,
            # platform_message_id, active, compacted — every column but the words.
            for i in (0, 1, 2, 4, 5, 6, 7, 11, 12, 13):
                self.assertEqual(a[i], b[i], "column %d of message %s changed" % (i, b[0]))
        self.assertEqual(self.q("SELECT id, source, user_id, session_key, chat_id, chat_type, thread_id"
                                " FROM sessions WHERE id=?", SLACK_SID), sess_before)
        self.assertEqual(self.q("SELECT count(*) FROM sessions")[0][0], 2)

    def test_what_moe_did_stays(self):
        """The tool row and the assistant's tool_calls are the claim Moe wrote —
        what it learned, which the memory rule allows. An obligation not yet
        delivered keeps its content: it still has to be sent."""
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        self.assertEqual(self.q("SELECT content FROM messages WHERE session_id=? AND role='tool'", SLACK_SID),
                         [(TOOL_RESULT,)])
        self.assertEqual(self.q("SELECT tool_calls FROM messages WHERE session_id=? AND tool_calls IS NOT NULL",
                                SLACK_SID), [(TOOL_ARGS,)])
        self.assertEqual(self.q("SELECT content, state, session_key FROM delivery_obligations"
                                " WHERE obligation_id='ob-slack-1'")[0], ("", "delivered", SLACK_KEY))
        self.assertEqual(self.q("SELECT content FROM delivery_obligations WHERE obligation_id='ob-slack-2'")[0][0],
                         "a reply still waiting to be sent")
        text = self.read(self.slack_jsonl)
        self.assertIn('"tool_use"', text)
        self.assertIn(TOOL_RESULT.replace('"', '\\"'), text)

    def test_a_title_made_from_the_words_goes_and_a_persons_own_stays(self):
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        title = self.q("SELECT title FROM sessions WHERE id=?", SLACK_SID)[0][0]
        self.assertTrue(title.startswith(self.mod.TITLE_PREFIX), title)
        self.assertNotIn("Berlin", title)
        # Reset with a title the person typed.
        con = sqlite3.connect(self.db)
        con.execute("UPDATE sessions SET title='my ops channel', title_source='user' WHERE id=?", (SLACK_SID,))
        con.commit(); con.close()
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        self.assertEqual(self.q("SELECT title FROM sessions WHERE id=?", SLACK_SID)[0][0], "my ops channel")

    def test_thinking_blocks_are_dropped_not_rewritten(self):
        """A thinking block is signed over its text; a resumed child hands
        earlier blocks back to the API, and a rewritten one would be refused.
        So it goes, and a message left with nothing gets a marker text block."""
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        lines = [json.loads(l) for l in self.read(self.slack_jsonl).splitlines()]
        thinking_line = [l for l in lines if l.get("uuid") == "u-assistant-3"][0]
        blocks = thinking_line["message"]["content"]
        self.assertEqual([b["type"] for b in blocks], ["text"])
        self.assertEqual(blocks[0]["text"], self.mod.MARKER)
        self.assertNotIn("sig==", json.dumps(lines))

    # -- timing ---------------------------------------------------------------
    def test_rows_written_after_the_hook_are_caught_by_the_deferred_pass(self):
        """The gateway queues transcript writes and flushes them after
        `agent:end` (gateway/session.py `_dirty_transcripts`; run.py persists a
        user row after the hook on one path). One pass would miss the very
        turn it fired for."""
        os.environ["MOE_NO_VERBATIM_DELAYS"] = "0.05"
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        late_ask = "and move the Oslo one too while you are at it"
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO messages(session_id, role, content, timestamp) VALUES (?,?,?,?)",
                    (SLACK_SID, "user", late_ask, 6.0))
        con.execute("INSERT INTO messages(session_id, role, content, timestamp) VALUES (?,?,?,?)",
                    (SLACK_SID, "assistant", "Moved that one too.", 7.0))
        con.commit(); con.close()
        self.assertIn(late_ask, self.blob(), "the late row must exist before the deferred pass")
        self.go(asyncio.sleep(0.4))
        self.assertNotIn(late_ask, self.blob())

    def test_delays_unset_means_the_defaults_and_empty_means_none(self):
        """Found by the suite's own stray-task warnings: `or` read a set-and-
        empty variable as unset and scheduled the default passes anyway."""
        os.environ["MOE_NO_VERBATIM_DELAYS"] = ""
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        # Only the retry task: the fixture has a reply still owed elsewhere.
        self.assertEqual(self.mod._pending, {self.mod._retry_task})
        os.environ.pop("MOE_NO_VERBATIM_DELAYS")
        self.assertEqual(self.mod._delays(), [2.0, 15.0, 90.0])
        os.environ["MOE_NO_VERBATIM_DELAYS"] = "1, x, -3, 0.5"
        self.assertEqual(self.mod._delays(), [1.0, 0.0, 0.5])

    def test_startup_sweeps_a_session_that_had_no_next_turn(self):
        """The last Slack turn before the gateway stopped has no `agent:end`
        after its rows were flushed. Startup is the pass that gets it — in
        the background, so the gateway's startup is not held by it."""
        self.go(self.mod.handle("gateway:startup", {}))
        self.assertEqual(len(self.mod._pending), 1, "the sweep must be a background task")
        self.settle()
        blob = self.blob()
        self.assertNotIn(SLACK_ASK, blob)
        self.assertNotIn(SLACK_REPLY, blob)
        self.assertNotIn(SLACK_ASK, self.read(self.slack_jsonl))
        self.assertIn(TG_ASK, blob)
        self.assertIn(TG_ASK, self.read(self.tg_jsonl))

    def test_a_second_pass_changes_nothing(self):
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        st = os.stat(self.slack_jsonl)
        rows = self.rows(SLACK_SID)
        os.utime(self.slack_jsonl, (st.st_atime, st.st_mtime - 100))
        counts = self.mod.scrub_session(SLACK_SID)
        self.assertEqual(counts, {"sessions": 1, "messages": 0, "titles": 0, "obligations": 0,
                                  "failed": 0, "held": 0, "transcript_lines": 0})
        self.assertEqual(os.stat(self.slack_jsonl).st_mtime, st.st_mtime - 100, "the file was rewritten for nothing")
        self.assertEqual(self.rows(SLACK_SID), rows)

    # -- the marker, the receipt, the paths -------------------------------------
    def test_the_marker_names_the_platform_and_the_rule_and_nothing_said(self):
        self.assertIn("slack", self.mod.MARKER)
        self.assertIn("no verbatim copy", self.mod.MARKER)
        self.assertLess(len(self.mod.MARKER), 120)

    def test_the_receipt_carries_counts_and_no_words(self):
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        path = os.path.join(self.moe, "logs", "no-verbatim.jsonl")
        text = self.read(path)
        rows = [json.loads(l) for l in text.splitlines()]
        self.assertEqual(rows[0]["session_id"], SLACK_SID)
        self.assertEqual(rows[0]["messages"], 2)
        self.assertEqual(rows[0]["obligations"], 1)
        self.assertGreaterEqual(rows[0]["transcript_lines"], 5)
        for words in (SLACK_ASK, SLACK_REPLY, SLACK_THINK):
            self.assertNotIn(words, text)
        self.assertEqual(oct(os.stat(path).st_mode & 0o777), "0o600")

    def test_both_runtimes_paths_follow_hermes_home(self):
        """The Mac's HERMES_HOME is ~/.hermes; the machine's is /opt/data. One
        variable, both paths, nothing hard-wired to a home directory."""
        os.environ["HERMES_HOME"] = "/opt/data"
        self.assertEqual(self.mod.state_db_path(), "/opt/data/state.db")
        self.assertTrue(self.mod.transcript_paths(SLACK_SID) == [])   # nothing there, and no error
        cid = self.mod.claude_session_id(SLACK_SID)
        os.environ["HERMES_HOME"] = self.hermes
        self.assertEqual(self.mod.transcript_paths(SLACK_SID), [self.slack_jsonl])
        self.assertTrue(self.slack_jsonl.endswith(cid + ".jsonl"))
        os.environ.pop("HERMES_HOME")
        self.assertEqual(self.mod.state_db_path(), os.path.expanduser("~/.hermes/state.db"))

    def test_the_claude_session_id_is_the_forks(self):
        """The transcript is found by an id derived the way the fork derives
        it. If the fork moves its namespace this must go red, so it reads the
        fork when the fork is on the path (test-plugins.sh puts it there)."""
        try:
            from agent import claude_code_runtime as rt
        except Exception as e:  # noqa: BLE001
            self.skipTest("hermes-agent not importable here (%s): the namespace is pinned, not compared"
                          % type(e).__name__)
        self.assertEqual(rt._CLAUDE_SESSION_NAMESPACE, self.mod.CLAUDE_SESSION_NAMESPACE)

        class _A:  # what _claude_session_id_for reads
            session_id = SLACK_SID
        self.assertEqual(rt._claude_session_id_for(_A()), self.mod.claude_session_id(SLACK_SID))

    def test_nothing_raises_when_there_is_no_store(self):
        os.environ["HERMES_HOME"] = tempfile.mkdtemp(prefix="moe-no-verbatim-empty-")
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        self.go(self.mod.handle("gateway:startup", {}))
        self.settle()

    def test_other_events_and_other_platforms_do_nothing(self):
        before = self.blob()
        self.go(self.mod.handle("agent:start", SLACK_CTX))
        self.go(self.mod.handle("agent:end", dict(SLACK_CTX, platform="discord")))
        self.go(self.mod.handle("agent:end", dict(SLACK_CTX, platform="")))
        self.go(self.mod.handle("agent:end", dict(SLACK_CTX, session_id="")))
        self.assertEqual(self.blob(), before)


class ReviewFindingsTest(_Scratch):
    """One falsifier per finding of the 2026-09-15 review of this hook. Each
    was a way the words stayed while a receipt — or silence — said otherwise."""

    def add_slack_session(self, sid, ask, reply, title=None, title_source="llm",
                          parent=None, key=None, with_transcript=True):
        if title is None:
            title = "Thursday plans (%s)" % sid      # sessions.title is UNIQUE
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO sessions(id, source, user_id, session_key, chat_id, chat_type,"
                    " parent_session_id, started_at, title, title_source) VALUES (?,?,?,?,?,?,?,?,?,?)",
                    (sid, "slack", "U1", key or ("agent:main:slack:group:C0ABCDEF:%s" % sid), "C0ABCDEF",
                     "group", parent, 1.0, title, title_source))
        con.execute("INSERT INTO messages(session_id, role, content, timestamp) VALUES (?,?,?,?)",
                    (sid, "user", ask, 2.0))
        con.execute("INSERT INTO messages(session_id, role, content, timestamp) VALUES (?,?,?,?)",
                    (sid, "assistant", reply, 3.0))
        con.commit(); con.close()
        if with_transcript:
            return write_transcript(self.hermes, sid, transcript_lines(sid, ask, reply, "hm"))

    def test_two_slack_sessions_from_one_day_are_both_scrubbed(self):
        """Gateway ids are date-prefixed (`20260913_211535_cb050bb9`, the live
        Telegram row), and `sessions.title` is UNIQUE. A title built from a
        prefix of the id collided within a day, the unique index refused it,
        and the whole scrub rolled back — every pass, for ever — for the
        second session of the day."""
        a, b = "20260915_090000_aaaaaaaa", "20260915_091500_bbbbbbbb"
        self.add_slack_session(a, "the Oslo numbers are wrong, fix them", "Fixed the Oslo numbers.")
        self.add_slack_session(b, "and book the Oslo flight for Marta", "Booked; Marta has it.",
                               title="Oslo flight")
        self.go(self.mod.handle("agent:end", dict(SLACK_CTX, session_id=a)))
        self.go(self.mod.handle("agent:end", dict(SLACK_CTX, session_id=b)))
        blob = self.blob()
        for words in ("Oslo numbers", "Oslo flight", "Marta"):
            self.assertNotIn(words, blob)
        titles = self.q("SELECT title FROM sessions WHERE id IN (?,?)", a, b)
        self.assertEqual(len({t for (t,) in titles}), 2, titles)
        receipts = [json.loads(l) for l in self.read(os.path.join(self.moe, "logs", "no-verbatim.jsonl")).splitlines()]
        self.assertEqual([r["failed"] for r in receipts], [0, 0])

    def test_a_transcript_written_under_a_mapped_id_is_scrubbed_too(self):
        """The transport reads hermes-sessions.json FIRST (`mapped or
        session_id`): a pre-warmed spare or a refused --resume leaves the
        turn's transcript under a uuid4 the deterministic path never names."""
        mapped = str(uuid.uuid4())
        d = os.path.join(self.hermes, "claude-code")
        with open(os.path.join(d, "hermes-sessions.json"), "w") as f:
            json.dump({SLACK_SID: mapped, TG_SID: str(uuid.uuid4())}, f)
        p = os.path.join(d, "projects", "-scratch-claude-code-workspace", mapped + ".jsonl")
        with open(p, "w") as f:
            for l in transcript_lines(SLACK_SID, SLACK_ASK, SLACK_REPLY, SLACK_THINK):
                l["sessionId"] = mapped
                f.write(json.dumps(l) + "\n")
        self.assertEqual(self.mod.transcript_paths(SLACK_SID), [p, self.slack_jsonl])
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        for path in (p, self.slack_jsonl):
            text = self.read(path)
            self.assertNotIn(SLACK_ASK, text, path)
            self.assertIn(self.mod.MARKER, text)
        # The map itself is untouched: it is how the next turn finds its child.
        with open(os.path.join(d, "hermes-sessions.json")) as f:
            self.assertEqual(json.load(f)[SLACK_SID], mapped)

    def test_a_compression_child_is_scrubbed_with_the_parent_it_was_split_from(self):
        """Compression mid-turn moves the turn's rows to a child session while
        agent:end still names the parent; the child inherits `source`."""
        child = "20260915_100000_cc000000"
        self.add_slack_session(child, "the Berlin follow-up, from the compressed half",
                               "Noted the Berlin follow-up.", parent=SLACK_SID, key=SLACK_KEY)
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        blob = self.blob()
        self.assertNotIn("compressed half", blob)
        self.assertNotIn("Berlin follow-up", blob)
        self.assertNotIn("compressed half", self.read(self.mod.transcript_paths(child)[0]))
        # A Telegram child of a Slack parent is not a thing, but the guard is
        # the child's own `source`: a child that is not Slack stays.
        con = sqlite3.connect(self.db)
        con.execute("UPDATE sessions SET source='telegram' WHERE id=?", (child,))
        con.execute("UPDATE messages SET content='kept because the child is telegram' WHERE session_id=? AND role='user'", (child,))
        con.commit(); con.close()
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        self.assertIn("kept because the child is telegram", self.blob())

    def test_a_null_title_source_is_the_persons_and_a_derived_one_becomes_llm(self):
        """hermes_state._title_rank treats NULL as the person's ('refuse to
        overwrite it'); this hook must agree. And a scrubbed title carries an
        explicit provenance so a 'derived' re-title from the words cannot put
        them back."""
        nul, der = "20260915_110000_dd000000", "20260915_111500_ee000000"
        self.add_slack_session(nul, "hand-titled thread words", "ok", title="ops (typed by me)", title_source=None)
        self.add_slack_session(der, "derived-titled thread words", "ok", title="derived-titled thread", title_source="derived")
        self.go(self.mod.handle("gateway:startup", {}))
        self.settle()
        self.assertEqual(self.q("SELECT title, title_source FROM sessions WHERE id=?", nul)[0], ("ops (typed by me)", None))
        self.assertEqual(self.q("SELECT title, title_source FROM sessions WHERE id=?", der)[0],
                         (self.mod.TITLE_PREFIX + der, "llm"))
        self.assertNotIn("hand-titled thread words", self.blob())

    def test_a_lone_surrogate_line_does_not_stop_the_transcript_being_rewritten(self):
        """JavaScript's JSON.stringify writes a split emoji as "\\ud83d";
        json.loads accepts it and utf-8 refuses it. That line used to raise
        out of the pass after the store had committed — the store said
        'done', the transcript kept every word."""
        # The surrogate sits in a field the rewrite KEEPS (gitBranch) on a line
        # it CHANGES (the text) — so re-encoding the changed line meets it. In
        # the text itself it would be replaced by the marker and prove nothing.
        with open(self.slack_jsonl, "a", encoding="utf-8") as f:
            f.write(json.dumps({"type": "user", "uuid": "u-user-99", "parentUuid": "u-assistant-6",
                                "sessionId": "x", "gitBranch": "SURROGATE",
                                "message": {"role": "user", "content": [
                                    {"type": "text", "text": "emoji cut in half"}]}})
                    .replace('"SURROGATE"', '"\\ud83d"') + "\n")
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        text = self.read(self.slack_jsonl)
        self.assertNotIn("emoji cut in half", text)
        self.assertNotIn(SLACK_ASK, text)
        self.assertIn("\\ud83d", text, "the surrogate survives as the escape JavaScript wrote")
        for l in text.splitlines():
            json.loads(l)     # every line is still JSON

    def test_one_refused_session_does_not_take_the_others_with_it(self):
        """One transaction per session. Here the second session's scrubbed
        title is already taken by a title the person typed on another row, so
        the unique index refuses it — and the first and third are still done,
        and the receipt says one failed rather than saying nothing."""
        a, b, c = "20260915_120000_a1000000", "20260915_120500_b1000000", "20260915_121000_c1000000"
        for sid in (a, b, c):
            self.add_slack_session(sid, "words of %s" % sid, "reply to %s" % sid)
        self.add_slack_session("20260915_130000_ff000000", "a fourth", "ok",
                               title=self.mod.TITLE_PREFIX + b, title_source="user", with_transcript=False)
        self.go(self.mod.handle("gateway:startup", {}))
        self.settle()
        blob = self.blob()
        self.assertNotIn("words of %s" % a, blob)
        self.assertNotIn("words of %s" % c, blob)
        self.assertIn("words of %s" % b, blob, "b's pass was refused; its words are still there THIS pass")
        receipts = [json.loads(l) for l in self.read(os.path.join(self.moe, "logs", "no-verbatim.jsonl")).splitlines()]
        self.assertEqual(receipts[-1]["failed"], 1)
        self.assertGreaterEqual(receipts[-1]["sessions"], 4)

    def test_a_pass_for_a_session_waits_for_the_one_already_running(self):
        """Passes for one session overlap by design (+2 s of message 1 meets
        the immediate pass of message 2). Serialised per session, so the slower
        one cannot replace a newer transcript with its older read. This is the
        falsifier for the lock itself: the racing test below stays green with
        the lock removed (the window is a few microseconds on a small file),
        which the repo's own rule calls a check that cannot fail."""
        import threading
        lock = self.mod._lock_for(SLACK_SID)
        finished = threading.Event()

        def second():
            self.mod.scrub_session(SLACK_SID)
            finished.set()
        with lock:
            t = threading.Thread(target=second)
            t.start()
            self.assertFalse(finished.wait(0.3), "a second pass ran while the first held the session")
            self.assertIn(SLACK_ASK, self.blob(), "…and it must not have rewritten anything meanwhile")
        self.assertTrue(finished.wait(5.0), "the second pass never ran after the first let go")
        t.join()
        self.assertNotIn(SLACK_ASK, self.blob())
        # A different session is not held up by this one.
        other = self.mod._lock_for(TG_SID)
        self.assertIsNot(other, lock)

    def test_two_passes_for_one_session_at_once_lose_no_line(self):
        """Racing passes on one transcript: no line lost, no temp file left.
        Not the lock's falsifier (see above) — the temp-file half of it is:
        with a shared O_TRUNC path both writers truncate one inode."""
        import threading
        before = len(self.read(self.slack_jsonl).splitlines())
        errors = []

        def work():
            try:
                for _ in range(15):
                    self.mod.scrub_session(SLACK_SID)
                    with open(self.slack_jsonl, "a", encoding="utf-8") as f:
                        f.write(json.dumps({"type": "queue-operation", "operation": "enqueue",
                                            "sessionId": "x"}) + "\n")
            except Exception as e:  # noqa: BLE001
                errors.append(e)
        threads = [threading.Thread(target=work) for _ in range(4)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        self.assertEqual(errors, [])
        lines = self.read(self.slack_jsonl).splitlines()
        self.assertEqual(len(lines), before + 4 * 15, "a line was lost to a racing rewrite")
        uuids = [json.loads(l).get("uuid") for l in lines[:before]]
        self.assertEqual(uuids, ["u-%s-%d" % (k, n) for k, n in
                                 (("attachment", 0), ("queue-operation", 1), ("user", 2), ("assistant", 3),
                                  ("assistant", 4), ("user", 5), ("assistant", 6), ("user", 7))] + [None, None])
        self.assertEqual(glob_tmp(os.path.dirname(self.slack_jsonl)), [], "a temp file was left behind")


class RecoveryTest(_Scratch):
    """No word goes while Hermes could still need it. A gateway killed after
    `agent:end` and before its reply was recorded rebuilt that reply from
    `messages`, which this hook had already rewritten: the reply was lost and
    MARKER was recorded as the one owed (reproduced 2026-11-29)."""

    def sql(self, sql, *args):
        con = sqlite3.connect(self.db)
        con.execute(sql, args)
        con.commit()
        con.close()

    def route(self, **fields):
        self.sql("UPDATE gateway_routing SET entry_json=? WHERE session_key=?",
                 json.dumps({"session_key": SLACK_KEY, "session_id": SLACK_SID, **fields}), SLACK_KEY)

    def everything(self):
        return (self.q("SELECT * FROM messages ORDER BY id"), self.q("SELECT * FROM sessions ORDER BY id"),
                self.q("SELECT * FROM delivery_obligations ORDER BY obligation_id"), self.read(self.slack_jsonl))

    def assertHeld(self):
        before = self.everything()
        for event, ctx in (("agent:end", SLACK_CTX), ("gateway:startup", {})):
            self.go(self.mod.handle(event, ctx))
            self.settle()
            self.assertEqual(self.everything(), before, "words Hermes may still need were changed at " + event)
        self.assertTrue(self.mod._waiting, "and it must be tried again")

    def assertCleaned(self):
        self.mod.scrub_session(SLACK_SID)
        self.assertNotIn(SLACK_REPLY, self.blob())
        self.assertNotIn(SLACK_ASK, self.read(self.slack_jsonl))

    def test_a_marked_turn(self):
        self.route(active_turn_token="t1")
        self.assertHeld()
        self.route()
        self.assertCleaned()

    def test_an_interrupted_turn_that_will_be_run_again(self):
        self.route(resume_pending=True, last_resume_marked_at="2026-01-01T00:00:00")
        self.assertHeld()          # no Hermes loaded, so no rule that says it is over

    def test_an_interrupted_turn_is_over_by_hermess_own_rule(self):
        import sys
        import types
        import unittest.mock as mock
        seen = []
        run = types.SimpleNamespace(_is_fresh_gateway_interruption=lambda at, window_secs: (
            seen.append((at.year, window_secs)), at.year >= 2026)[1])
        life = types.SimpleNamespace(auto_continue_freshness_window=lambda: 3600.0)
        with mock.patch.dict(sys.modules, {"gateway.run": run, "gateway.session_lifecycle": life}):
            self.route(resume_pending=True, last_resume_marked_at="2026-01-01T00:00:00")
            self.assertHeld()
            self.route(resume_pending=True, last_resume_marked_at="2025-01-01T00:00:00")
            self.assertCleaned()
        self.assertIn((2025, 3600.0), seen)

    def test_a_reply_still_owed(self):
        for state in ("pending", "attempting", "failed", "a state this hook has never heard of"):
            self.sql("UPDATE delivery_obligations SET state=?, created_at=1 WHERE obligation_id='ob-slack-1'", state)
            self.assertHeld()
        self.sql("UPDATE delivery_obligations SET state='abandoned' WHERE obligation_id='ob-slack-1'")
        self.assertCleaned()
        self.assertEqual(self.q("SELECT content FROM delivery_obligations WHERE obligation_id='ob-slack-1'"), [("",)],
                         "a reply given up on is not kept either")

    def test_a_reply_past_hermess_own_limit_is_not_owed(self):
        import sys
        import types
        import unittest.mock as mock
        self.sql("UPDATE delivery_obligations SET created_at=?", __import__("time").time() - 100)
        self.sql("UPDATE delivery_obligations SET state='attempting' WHERE obligation_id='ob-slack-1'")
        with mock.patch.dict(sys.modules, {"gateway.delivery_ledger": types.SimpleNamespace(STALE_AFTER_SECONDS=1000)}):
            self.assertHeld()
        with mock.patch.dict(sys.modules, {"gateway.delivery_ledger": types.SimpleNamespace(STALE_AFTER_SECONDS=50)}):
            self.assertCleaned()

    def test_a_message_running_or_unknown(self):
        self.sql("INSERT INTO session_admissions VALUES ('a', ?, 'started')", SLACK_SID)
        for status in ("started", "unknown"):
            self.sql("UPDATE session_admissions SET status=?", status)
            self.assertHeld()
        self.sql("UPDATE session_admissions SET status='terminal'")
        self.assertCleaned()

    def test_the_state_is_missing_or_cannot_be_read(self):
        self.sql("UPDATE gateway_routing SET entry_json='{not json' WHERE session_key=?", TG_KEY)
        self.assertHeld()
        self.sql("DROP TABLE gateway_routing")
        self.assertHeld()

    def test_a_compressed_turn_holds_the_conversation_it_came_from(self):
        self.sql("INSERT INTO sessions(id, source, parent_session_id, started_at) VALUES ('child','slack',?,2)", SLACK_SID)
        self.route(session_id="child", active_turn_token="t1")
        self.sql("UPDATE sessions SET session_key=NULL")      # only the parent link says so
        self.assertHeld()

    def test_another_conversations_delivered_reply_waits_for_its_own_turn(self):
        """Hermes compares that content to avoid sending it a second time."""
        other = SLACK_KEY + ":other"
        self.sql("UPDATE delivery_obligations SET state='delivered' WHERE obligation_id='ob-slack-2'")
        self.sql("INSERT INTO gateway_routing(session_key, entry_json, updated_at) VALUES (?,?,1)",
                 other, json.dumps({"session_id": "x", "active_turn_token": "t2"}))
        self.assertCleaned()
        self.assertEqual(self.q("SELECT content FROM delivery_obligations WHERE obligation_id='ob-slack-2'"),
                         [("a reply still waiting to be sent",)])

    def test_a_turn_that_starts_while_the_pass_waits_for_the_store(self):
        """The check is inside the rewriting transaction, not before it."""
        import threading
        con = sqlite3.connect(self.db, isolation_level=None, check_same_thread=False)
        con.execute("BEGIN IMMEDIATE")
        out = []
        t = threading.Thread(target=lambda: out.append(self.mod.scrub_session(SLACK_SID)))
        t.start()
        t.join(0.4)
        self.assertTrue(t.is_alive(), "the pass must be waiting for the store")
        con.execute("UPDATE gateway_routing SET entry_json=? WHERE session_key=?",
                    (json.dumps({"session_id": SLACK_SID, "active_turn_token": "t3"}), SLACK_KEY))
        con.execute("COMMIT")
        con.close()
        t.join(5)
        self.assertEqual((out[0]["held"], out[0]["messages"]), (1, 0))
        self.assertIn(SLACK_REPLY, self.blob())

    def test_what_was_held_is_cleaned_with_no_other_message_or_restart(self):
        self.sql("DELETE FROM delivery_obligations WHERE obligation_id='ob-slack-2'")
        for event, ctx in (("agent:end", SLACK_CTX), ("gateway:startup", {})):
            with self.subTest(event):
                os.environ["MOE_NO_VERBATIM_RETRY"] = "0.1"
                self.sql("UPDATE messages SET content=? WHERE session_id=? AND role='assistant'"
                         " AND tool_calls IS NULL", SLACK_REPLY, SLACK_SID)
                self.route(active_turn_token="t1")
                self.go(self.mod.handle(event, ctx))
                self.go(asyncio.sleep(0.35))
                self.assertIn(SLACK_REPLY, self.blob(), "several tries, still held")
                self.route()
                self.go(asyncio.sleep(0.5))
                self.assertNotIn(SLACK_REPLY, self.blob())
                self.assertTrue(self.mod._retry_task.done(), "nothing left, so nothing keeps running")
        self.assertEqual(len(self.read(os.path.join(self.moe, "logs", "no-verbatim.jsonl")).splitlines()), 2,
                         "a try that changed nothing leaves no receipt")


    # -- state Hermes keeps outside the store ---------------------------------
    def spool(self, **payload):
        d = os.path.join(self.hermes, "pending_messages")
        os.makedirs(d, exist_ok=True)
        p = os.path.join(d, "pending-1.json")
        with open(p, "w", encoding="utf-8") as f:
            json.dump(payload, f)
        return p

    def test_messages_hermes_has_still_to_write_to_the_store(self):
        for payload in ({"session_key": SLACK_KEY, "reason": "shutdown", "data": {"text": "x"}},
                        {"session_key": SLACK_SID, "reason": "transcript_cap_drop",
                         "data": {"session_id": SLACK_SID, "message": {"role": "user", "content": "x"}}}):
            path = self.spool(**payload)
            self.assertHeld()
        os.unlink(path)
        self.assertCleaned()

    def test_a_snapshot_hermes_never_replays_holds_nothing(self):
        self.spool(session_key=SLACK_KEY, reason="shutdown-with-unpersisted-agent-history", messages=[])
        self.assertCleaned()

    def test_a_message_nobody_has_answered_is_kept_until_somebody_does(self):
        self.mod.scrub_session(SLACK_SID)
        ask = "and is the Oslo one still on"
        self.sql("INSERT INTO messages(session_id, role, content, timestamp) VALUES (?,'user',?,6)", SLACK_SID, ask)
        self.sql("INSERT INTO messages(session_id, role, content, tool_calls, timestamp)"
                 " VALUES (?,'assistant','Let me look.',?,7)", SLACK_SID, TOOL_ARGS)
        self.assertHeld()          # a step on the way is not an answer
        self.sql("INSERT INTO messages(session_id, role, content, timestamp) VALUES (?,'assistant','It is.',8)", SLACK_SID)
        self.mod.scrub_session(SLACK_SID)
        self.assertNotIn(ask, self.blob())

    def test_an_unanswered_message_goes_when_the_conversation_has_ended(self):
        self.mod.scrub_session(SLACK_SID)
        self.sql("ALTER TABLE sessions ADD COLUMN ended_at REAL")
        ask = "never mind about Oslo"
        self.sql("INSERT INTO messages(session_id, role, content, timestamp) VALUES (?,'user',?,6)", SLACK_SID, ask)
        self.assertHeld()
        self.sql("UPDATE sessions SET ended_at=9 WHERE id=?", SLACK_SID)
        self.mod.scrub_session(SLACK_SID)
        self.assertNotIn(ask, self.blob())

    def mirror(self, text):
        os.makedirs(os.path.join(self.hermes, "sessions"), exist_ok=True)
        with open(os.path.join(self.hermes, "sessions", "sessions.json"), "w", encoding="utf-8") as f:
            f.write(text)

    def test_a_turn_marked_only_in_sessions_json(self):
        entry = {"session_id": SLACK_SID, "active_turn_token": "t1", "active_turn_started_at": "2026-01-01T00:00:00+00:00"}
        self.mirror(json.dumps({"_README": "x", SLACK_KEY: entry}))
        self.assertCleaned()       # the table has this conversation, and it decides

    def test_a_turn_marked_only_in_sessions_json_with_no_row_in_the_table(self):
        entry = {"session_id": SLACK_SID, "active_turn_token": "t1", "active_turn_started_at": "2026-01-01T00:00:00+00:00"}
        self.sql("DELETE FROM gateway_routing WHERE session_key=?", SLACK_KEY)
        self.mirror(json.dumps({"_README": "x", SLACK_KEY: entry}))
        self.assertHeld()
        self.mirror("{not json")
        self.assertHeld()
        self.mirror("{}")
        self.assertCleaned()

    # -- the transcript -------------------------------------------------------
    def test_a_transcript_that_changed_since_it_was_read_is_left_for_the_next_pass(self):
        real = self.mod._has_words
        prepare = self.mod._prepare_transcript
        new = json.dumps({"type": "user", "message": {"role": "user", "content": "a new turn's line"}}) + "\n"

        def late(path):
            out = prepare(path)
            with open(path, "a", encoding="utf-8") as f:
                f.write(new)
            return out
        self.mod._prepare_transcript = late
        self.mod.scrub_session(SLACK_SID)
        self.assertIn(new, self.read(self.slack_jsonl), "a line written meanwhile was lost")
        self.assertIn(SLACK_SID, self.mod._waiting)
        self.assertEqual(glob_tmp(os.path.dirname(self.slack_jsonl)), [])
        self.mod._prepare_transcript = prepare
        self.mod.scrub_session(SLACK_SID)
        self.assertNotIn(SLACK_ASK, self.read(self.slack_jsonl))
        self.assertIs(self.mod._has_words, real)

    def test_no_turn_can_start_while_the_transcript_is_swapped(self):
        """Hermes writes to the store before a turn starts."""
        real, tried = os.replace, []

        def swap(a, b):
            con = sqlite3.connect(self.db, timeout=0)
            try:
                con.execute("INSERT INTO session_admissions VALUES ('b', ?, 'started')", (SLACK_SID,))
                tried.append("started")
            except sqlite3.OperationalError as e:
                tried.append(str(e))
            finally:
                con.close()
            real(a, b)
        self.mod.os.replace = swap
        try:
            self.mod.scrub_session(SLACK_SID)
        finally:
            self.mod.os.replace = real
        self.assertEqual(tried, ["database is locked"])

    # -- the retry task -------------------------------------------------------
    def test_there_is_one_retry_task_and_an_error_does_not_end_it(self):
        self.sql("DELETE FROM delivery_obligations WHERE obligation_id='ob-slack-2'")
        os.environ["MOE_NO_VERBATIM_RETRY"] = "0.05"
        self.route(active_turn_token="t1")
        self.go(self.mod.handle("agent:end", SLACK_CTX))
        task = self.mod._retry_task
        for event, ctx in (("agent:end", SLACK_CTX), ("gateway:startup", {}), ("agent:end", SLACK_CTX)):
            self.go(self.mod.handle(event, ctx))
        self.settle()
        self.assertIs(self.mod._retry_task, task)
        self.assertEqual(self.mod._pending, {task})
        good, calls = self.mod._pass, []

        async def bad(*a):
            calls.append(a)
            raise RuntimeError("anything")
        self.mod._pass = bad
        self.go(asyncio.sleep(0.3))
        self.assertGreater(len(calls), 1)
        self.assertFalse(task.done())
        self.mod._pass = good
        real = self.mod._connect
        self.mod._connect = lambda p: (_ for _ in ()).throw(sqlite3.OperationalError("disk I/O error"))
        self.go(asyncio.sleep(0.3))
        self.assertFalse(task.done())
        self.mod._connect = real
        self.route()
        self.go(asyncio.sleep(0.4))
        self.assertNotIn(SLACK_REPLY, self.blob())
        self.assertTrue(task.done())

    def test_the_retry_task_does_not_hold_up_shutdown(self):
        import time
        self.route(active_turn_token="t1")

        async def gateway():
            await self.mod.handle("agent:end", SLACK_CTX)
            self.assertFalse(self.mod._retry_task.done())
        at = time.monotonic()
        asyncio.run(gateway())
        self.assertLess(time.monotonic() - at, 2)
        self.assertTrue(self.mod._retry_task.cancelled())

    def test_a_restart_picks_up_what_was_held(self):
        self.route(active_turn_token="t1")
        self.assertHeld()
        self.route()
        self.mod = load()          # nothing remembered
        self.go(self.mod.handle("gateway:startup", {}))
        self.settle()
        self.assertNotIn(SLACK_REPLY, self.blob())

    def test_a_reply_whose_conversation_is_gone_is_emptied_once_sent(self):
        self.mod.scrub_session(SLACK_SID)
        where = "SELECT content FROM delivery_obligations WHERE obligation_id='ob-slack-2'"
        self.assertEqual(self.q(where), [("a reply still waiting to be sent",)])
        self.assertIn("", self.mod._waiting)
        self.sql("UPDATE delivery_obligations SET state='delivered' WHERE obligation_id='ob-slack-2'")
        self.mod.scrub_sessions([""])
        self.assertEqual(self.q(where), [("",)])

    def test_unreadable_state_is_said_once_and_without_words(self):
        self.sql("UPDATE gateway_routing SET entry_json=? WHERE session_key=?", "{" + SLACK_ASK, TG_KEY)
        with self.assertLogs("gateway.moe-no-verbatim", "WARNING") as logs:
            self.mod.scrub_session(SLACK_SID)
            self.mod.sweep_all()
        self.assertEqual(len(logs.output), 1)
        self.assertNotIn("Berlin", logs.output[0])


def glob_tmp(d):
    return [n for n in os.listdir(d) if n.startswith(".no-verbatim-")]


if __name__ == "__main__":
    unittest.main()
