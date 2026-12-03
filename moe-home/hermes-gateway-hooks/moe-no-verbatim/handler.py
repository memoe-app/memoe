"""After a Slack reply is sent, the words go; what Moe learned stays.

THE PROMISE
-----------

On 2026-09-11 the owner decided how Moe treats Slack: "look at messages,
update memory, don't copy them into our DB". The ledger already keeps it where
Moe writes memory — ``sync_turn`` skips Slack turns — and the edge empties a
stored Slack body once the first reply chunk is sent. The G1 review
(2026-09-15) measured where verbatim copies were still being made, and the
owner chose to prune them rather than soften the promise. This hook is that
pruning. **Slack only**: every other platform's rows are left exactly as they
were, and the guard for that is the store's own word, not this hook's caller.

WHERE THE COPIES WERE (measured 2026-09-15, ``~/.hermes/state.db`` schema
version 30, read-only)
--------------------------------------------------------------------------

* ``messages.content`` — the user's words and the assistant's reply, one row
  each, ``role IN ('user','assistant')``. ``sessions.source`` is
  ``source.platform.value`` (gateway/session.py:2152), so a relayed Slack
  turn's session is ``source='slack'``.
* ``messages_fts`` (fts5, ``content='messages'``) and ``messages_fts_trigram``
  (fts5 over the view ``messages_fts_trigram_src``): two full-text indexes of
  the same column. Hermes's own ``AFTER UPDATE OF content`` triggers keep them
  in step, so rewriting ``content`` empties them too — the test proves it with
  a MATCH, not by trusting the trigger.
* ``sessions.title`` — auto-titled from the first message (``title_source``
  ``llm``/``derived``; 48 rows on this Mac). A person's own title
  (``title_source='user'``, and NULL, which ``hermes_state._title_rank``
  treats as the person's) is theirs and stays.
* ``delivery_obligations.content`` — the outbound reply, kept after
  ``state='delivered'`` (9 delivered rows on this Mac still carried it).
  Keyed by ``session_key = sessions.session_key`` (10/10 matched) and
  ``platform`` = the source platform.
* The Claude child's transcript, ``$HERMES_HOME/claude-code/projects/<cwd as
  dashes>/<id>.jsonl``. The id is one of two: the deterministic
  ``uuid5(_CLAUDE_SESSION_NAMESPACE, "hermes:<session id>")``
  (agent/claude_code_runtime.py ``_claude_session_id_for``; 28/28 non-cron
  sessions resolved that way), or — when the turn took a pre-warmed spare or
  a ``--resume`` was refused and the id rotated — a uuid4 recorded against the
  Hermes session id in ``$HERMES_HOME/claude-code/hermes-sessions.json``,
  which the transport reads FIRST (agent/transports/claude_code_session.py
  :1006, ``mapped or session_id``). Both are looked for. Lines of ``type``
  ``user`` carry ``message.content`` as a list of ``{type:text}`` blocks (472)
  or a plain string (3); ``assistant`` lines carry ``text``, ``thinking`` and
  ``tool_use`` blocks; ``last-prompt`` lines carry the words again as
  ``lastPrompt``; ``ai-title`` lines carry a title made from them.
  ``attachment`` lines of type ``prompt_snapshot`` are the system prompt, and
  ``queue-operation``'s ``operation`` is ``enqueue``/``dequeue`` — neither is
  touched.
* A session that was compressed mid-turn: the gateway moves the turn's rows
  to a child session (``sessions.parent_session_id`` → the one named in the
  hook context, ``source`` inherited) while ``agent:end`` still names the
  parent. The child is Slack too, so it is scrubbed with its parent — the
  named session and every descendant.

WHAT SURVIVES, deliberately
---------------------------

* Every id: the session row, ``session_key``, ``chat_id``, ``thread_id``,
  ``platform_message_id``, each message's ``id`` and ``timestamp``, the
  transcript's ``uuid``/``parentUuid``/``sessionId`` chain. A reply still
  threads, a retry still de-duplicates, a resume still resumes.
* ``role='tool'`` rows and the assistant's ``tool_calls``: that is what Moe
  *did* — the claim it wrote, the cron it set — which the memory rule allows.
  ``tool_use`` blocks in the transcript, likewise.
* A reply still owed, and its turn's words: see below.
* A title the person gave the session.

WHEN IT RUNS, AND WHAT IT WAITS FOR
-----------------------------------

Never while Hermes could still need the words. ``agent:end`` fires BEFORE the
reply is recorded or sent. The live send uses the in-memory ``response``, but
a gateway killed in between rebuilds the reply from ``messages`` on its next
start (gateway/run_startup.py ``_ledger_crash_left_replies``). Until
2026-11-29 this hook had already rewritten that row, so the reply was lost and
``MARKER`` was recorded as the reply owed. ``_recovery_needs`` reads the state
Hermes itself recovers from, inside the transaction that would rewrite:

* ``gateway_routing``: an entry's ``active_turn_token``. Hermes clears it only
  after the reply is in the ledger or nothing more is owed
  (gateway/platforms/base.py ``_release_turn_marker``), so "no token" never
  falls between the two. And ``resume_pending``: an interrupted turn is run
  again from its stored words, AFTER ``gateway:startup`` has fired, until
  Hermes's own freshness window says it will not be.
* ``delivery_obligations``: a reply not yet ``delivered`` or ``abandoned``,
  until Hermes's own ``STALE_AFTER_SECONDS``, past which both of its sweeps
  abandon a row instead of sending it.
* ``session_admissions``: a message ``started`` or ``unknown``. An ``unknown``
  one waits for a person (``/discard``), and so do its words.
* ``$HERMES_HOME/pending_messages``: messages Hermes has still to write to the
  store. It writes them after ``gateway:startup``, as messages nobody has
  answered, so a conversation also waits while its last word is the person's,
  until it is answered or the conversation ends.
* ``sessions.json``, for a conversation ``gateway_routing`` does not have:
  Hermes writes it when the table cannot be written, and imports it at start.

A conversation is held with its whole family (a compressed turn moves between
them). State that is missing or cannot be read holds every Slack conversation:
an entry that cannot be read does not say which sessions it was for.

Passes run at ``agent:end`` and after each of ``_DELAYS`` seconds (rows are
written late), and over every Slack session at ``gateway:startup``. Whatever
a pass leaves held or could not write is tried again every ``_RETRY_S``
seconds, only while there is something left, so a quiet machine needs neither
another message nor a restart. A restart starts again with every session.

HOW IT IS KEPT SMALL AND SAFE
-----------------------------

* **One transaction per session**, never one for the store: a row that
  cannot be written (a title the unique index refuses, say) costs that
  session that pass and nothing else. The startup sweep is a background task
  so startup is not held, and it commits as it goes.
* **The work is bounded, not the await.** ``asyncio.wait_for`` around a
  thread abandons the awaiter and leaves the thread holding the store's write
  lock; a session's transaction is short instead, and the store's own
  ``busy_timeout`` is the only wait.
* **The transcript is swapped inside the session's transaction**, through
  ``mkstemp`` in its own directory and a rename, and only if the file is the
  one that was read. Hermes must write to the store before a turn starts, so
  a turn that starts meanwhile waits a moment and none of its lines are lost.
* **What Hermes needs is read again only when it can have changed**
  (``_Held``), and a session with nothing to rewrite takes no write lock.
* **A transcript line that cannot be re-encoded** (a lone surrogate escape,
  which JavaScript's ``JSON.stringify`` emits for a split emoji) is written
  back as ASCII-escaped JSON; any other failure on one file is logged and the
  next file is still done.
* Nothing here raises. ``HookRegistry.emit`` only prints what escapes a
  handler and has no timeout of its own.

The child that is still alive holds the turn in its own memory until it
respawns — process memory, not a copy on disk.

WHAT IS LOGGED
--------------

One JSON line per pass that changed anything, to
``$MOE_HOME/logs/no-verbatim.jsonl``: the session id and counts. Never the
words — that would be the copy this file exists to remove.
"""

import asyncio
import datetime
import glob
import json
import logging
import os
import sqlite3
import sys
import tempfile
import threading
import time
import uuid

log = logging.getLogger("gateway.moe-no-verbatim")

PLATFORM = "slack"

#: What a scrubbed message says instead of its words. Names the platform and
#: the rule, and nothing that was said.
MARKER = "[slack: no verbatim copy kept — Moe keeps what it learned, not what was said]"
#: The title a Slack session carries once its auto-title is gone, followed by
#: the WHOLE session id: the store has ``UNIQUE INDEX idx_sessions_title_unique
#: ON sessions(title)`` and gateway ids are date-prefixed
#: (``20260913_211535_cb050bb9``), so a prefix of one collides within a day.
TITLE_PREFIX = "Slack — no copy kept "

#: agent/claude_code_runtime.py ``_CLAUDE_SESSION_NAMESPACE``. The test
#: compares this against the fork when the fork is importable.
CLAUDE_SESSION_NAMESPACE = uuid.UUID("6f1c0d2e-7b3a-4c8e-9a5d-2f4b8c1e7d90")
#: agent/transports/claude_code_session.py ``SESSION_MAP_FILENAME``.
SESSION_MAP_FILENAME = "hermes-sessions.json"

#: Seconds after ``agent:end`` at which the deferred passes run. The gateway
#: flushes its transcript queue within seconds; the last pass is for a store
#: that was locked twice.
_DEFAULT_DELAYS = "2,15,90"

#: Seconds between tries for what was held (``MOE_NO_VERBATIM_RETRY``).
_RETRY_S = 300.0
#: What is waiting: session ids, "" for owed replies whose conversation is
#: gone, or None for "every Slack session" (a pass that did not run at all).
_waiting = set()
_retry_task = None
#: What has been warned about, so a retry does not say it again.
_told = set()

_pending = set()
_locks_guard = threading.Lock()
_locks = {}


def _lock_for(session_id):
    with _locks_guard:
        lock = _locks.get(session_id)
        if lock is None:
            lock = _locks[session_id] = threading.Lock()
        return lock


# ---------------------------------------------------------------- where things are

def hermes_home():
    return os.environ.get("HERMES_HOME") or os.path.expanduser("~/.hermes")


def moe_home():
    return os.environ.get("MOE_HOME") or os.path.expanduser("~/.moe")


def state_db_path():
    return os.path.join(hermes_home(), "state.db")


def claude_config_dir():
    return os.path.join(hermes_home(), "claude-code")


def claude_session_id(hermes_session_id):
    return str(uuid.uuid5(CLAUDE_SESSION_NAMESPACE, "hermes:%s" % hermes_session_id))


def _session_map():
    """``{hermes session id: claude session id}`` as the transport reads it."""
    try:
        with open(os.path.join(claude_config_dir(), SESSION_MAP_FILENAME), encoding="utf-8") as fh:
            data = json.load(fh)
        return {str(k): str(v) for k, v in data.items()} if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def claude_session_ids(hermes_session_id, session_map=None):
    """Both ids the child may have written under — the mapped one first,
    the deterministic one always."""
    ids = []
    mapped = (session_map if session_map is not None else _session_map()).get(hermes_session_id)
    if mapped:
        ids.append(mapped)
    det = claude_session_id(hermes_session_id)
    if det not in ids:
        ids.append(det)
    return ids


def transcript_paths(hermes_session_id, session_map=None):
    """Every project directory: the child's cwd is configurable
    (``claude_code.cwd``), and the id is what identifies the file."""
    out = []
    for cid in claude_session_ids(hermes_session_id, session_map):
        pattern = os.path.join(claude_config_dir(), "projects", "*", cid + ".jsonl")
        out.extend(sorted(glob.glob(pattern)))
    return out


def _delays():
    # Unset means the defaults. Set and EMPTY means "no deferred passes" — a
    # test's way of asking for one pass — and `or` would have read that as
    # unset (the reverse of the trap moe-activity's _PATH documents).
    raw = os.environ.get("MOE_NO_VERBATIM_DELAYS")
    if raw is None:
        raw = _DEFAULT_DELAYS
    out = []
    for part in raw.split(","):
        part = part.strip()
        if not part:
            continue
        try:
            out.append(max(0.0, float(part)))
        except ValueError:
            continue
    return out


# ---------------------------------------------------------------- the store

def _connect(path):
    con = sqlite3.connect(path, timeout=5.0, isolation_level=None)
    con.execute("PRAGMA busy_timeout = 5000")
    return con


def _table_exists(con, name):
    return con.execute("SELECT 1 FROM sqlite_master WHERE type IN ('table','view') AND name=?",
                       (name,)).fetchone() is not None


def _has_column(con, table, column):
    return any(r[1] == column for r in con.execute("PRAGMA table_info(%s)" % table))


def _confirmed_slack_sessions(con, session_ids):
    """The Slack sessions among those named — by the store's own word — plus
    every descendant (a compression child carries the turn's rows under a new
    id while the hook context still names the parent). Returns
    ``[(id, session_key)]``."""
    if not session_ids:
        return []
    marks = ",".join("?" for _ in session_ids)
    if _has_column(con, "sessions", "parent_session_id"):
        sql = ("WITH RECURSIVE fam(id) AS ("
               "  SELECT id FROM sessions WHERE id IN (%s)"
               "  UNION SELECT s.id FROM sessions s JOIN fam ON s.parent_session_id = fam.id)"
               " SELECT s.id, s.session_key FROM sessions s JOIN fam ON s.id = fam.id"
               " WHERE s.source=?" % marks)
    else:
        sql = "SELECT id, session_key FROM sessions WHERE id IN (%s) AND source=?" % marks
    return con.execute(sql, (*session_ids, PLATFORM)).fetchall()


def _hermes(module, name):
    """A name from a Hermes module this gateway has loaded, else None. Never
    imports: outside the gateway there is no rule to borrow, so things wait."""
    return getattr(sys.modules.get(module), name, None)


def _resume_is_over(entry):
    """Whether Hermes would no longer run this interrupted turn again, by its
    own rule (``_schedule_resume_pending_sessions``). Unsure is no."""
    if entry.get("suspended"):
        return True
    fresh = _hermes("gateway.run", "_is_fresh_gateway_interruption")
    window = _hermes("gateway.session_lifecycle", "auto_continue_freshness_window")
    stamp = entry.get("last_resume_marked_at") or entry.get("updated_at")
    if not (fresh and window and stamp):
        return False
    try:
        if isinstance(stamp, str):
            stamp = datetime.datetime.fromisoformat(stamp)
        return not fresh(stamp, window_secs=window())
    except Exception:  # noqa: BLE001 - unsure
        return False


def _stale_before():
    """Owed replies created before this are never sent again, by Hermes's own
    limit; 0 (none are) when that limit is not at hand."""
    limit = _hermes("gateway.delivery_ledger", "STALE_AFTER_SECONDS")
    return time.time() - limit if isinstance(limit, (int, float)) and limit > 0 else 0.0


def _routing_entries(con):
    """``(session key, entry)`` for each conversation Hermes routes: its table
    and, for a key the table lacks, ``sessions.json``, which Hermes writes when
    the table could not be and imports at start. Raises on an entry that cannot
    be read: whose it was is unknown."""
    seen = set()
    for key, raw in con.execute("SELECT session_key, entry_json FROM gateway_routing"):
        seen.add(key)
        yield key, json.loads(raw), False
    try:
        with open(_mirror_path(), encoding="utf-8-sig") as f:
            mirror = json.load(f)
    except FileNotFoundError:
        return
    for key, entry in mirror.items():
        if not key.startswith("_") and key not in seen:
            yield key, entry, True


def _mirror_path():
    return os.path.join(hermes_home(), "sessions", "sessions.json")


def _spool_dir():
    return os.path.join(hermes_home(), "pending_messages")


def _spooled():
    """Session ids and keys with messages Hermes saved to disk and has still to
    write to the store (gateway/shutdown_flush.py). One that is not JSON is
    never replayed; a history snapshot is kept for a person, never replayed."""
    out = set()
    for path in glob.glob(os.path.join(glob.escape(_spool_dir()), "*.json")):
        try:
            with open(path, encoding="utf-8-sig") as f:
                d = json.load(f)
        except FileNotFoundError:          # replayed while we looked
            continue
        except (ValueError, RecursionError):
            continue
        if isinstance(d, dict) and d.get("reason") != "shutdown-with-unpersisted-agent-history":
            data = d.get("data") if isinstance(d.get("data"), dict) else {}
            out.update(x for x in (d.get("session_key"), data.get("session_id")) if isinstance(x, str) and x)
    return out


def _turn_is_over(entry, only_in_mirror):
    """A turn marker found only in ``sessions.json`` can be an old one that was
    never rewritten; Hermes acts on it only inside its freshness window."""
    return only_in_mirror and _resume_is_over({"updated_at": entry.get("active_turn_started_at")})


def _recovery_needs(con):
    """``(session ids, session keys)`` whose words Hermes may still need, or
    None when that cannot be known and nothing may be rewritten."""
    if not _table_exists(con, "gateway_routing"):
        return None
    ids, keys = set(), set()
    try:
        for key, entry, only_in_mirror in _routing_entries(con):
            sid = entry["session_id"]
            if ((entry.get("active_turn_token") and not _turn_is_over(entry, only_in_mirror))
                    or (entry.get("resume_pending") and not _resume_is_over(entry))):
                ids.add(sid)
                keys.add(key)
        spooled = _spooled()
    except (OSError, ValueError, TypeError, KeyError, AttributeError) as e:
        _warn_once("needs", "no-verbatim: Hermes's saved state could not be read (%s); "
                            "no Slack words are removed until it can be", type(e).__name__)
        return None
    _told.discard("needs")
    ids |= spooled
    keys |= spooled
    if _table_exists(con, "delivery_obligations"):
        keys.update(k for k, in con.execute(
            "SELECT session_key FROM delivery_obligations"
            " WHERE state NOT IN ('delivered','abandoned') AND created_at >= ?", (_stale_before(),)))
    if _table_exists(con, "session_admissions"):
        ids.update(i for i, in con.execute(
            "SELECT target_session_id FROM session_admissions WHERE status IN ('started','unknown')"))
    if not (ids or keys):
        return ids, keys
    lineage = _has_column(con, "sessions", "parent_session_id")
    rows = con.execute("SELECT id, session_key, %s FROM sessions"
                       % ("parent_session_id" if lineage else "NULL")).fetchall()
    ids.update(i for i, k, _ in rows if k and k in keys)
    # Up to the first ancestor, then down: everything in the same family.
    parent = {i: up for i, _, up in rows if up}
    children = {}
    for child, up in parent.items():
        children.setdefault(up, []).append(child)
    for step in (lambda i: [parent[i]] if i in parent else [], lambda i: children.get(i, [])):
        todo = list(ids)
        while todo:
            for other in step(todo.pop()):
                if other not in ids:
                    ids.add(other)
                    todo.append(other)
    keys.update(k for i, k, _ in rows if k and i in ids)
    return ids, keys


def _warn_once(what, message, *args):
    if what not in _told:
        _told.add(what)
        log.warning(message, *args)


class _Held:
    """``_recovery_needs``, read again only when it can have changed. Asked
    inside the rewriting transaction, so no turn can start between the answer
    and the write: ``data_version`` moves with every other connection's commit,
    and the two files are Hermes's only state outside the store."""

    def __init__(self, con):
        self.con, self.at, self.value = con, None, None

    def needs(self):
        at = [self.con.execute("PRAGMA data_version").fetchone()[0]]
        for path in (_mirror_path(), _spool_dir()):
            try:
                st = os.stat(path)
                at.append((st.st_ino, st.st_mtime_ns, st.st_size))
            except OSError as e:
                at.append(type(e).__name__)
        if self.value is None or at != self.at:
            self.value, self.at = _recovery_needs(self.con), at
        return self.value

    def __call__(self, sid, session_key):
        needs = self.needs()
        return (needs is None or sid in needs[0] or (session_key or "") in needs[1]
                or _unanswered(self.con, sid))


def _unanswered(con, sid):
    """Whether the conversation still ends in something the person said and
    Moe has not answered (a turn that failed, or a message Hermes replayed from
    disk). The next turn reads it. Over once it is answered, or once the
    conversation has ended or gone on under a compression child's id."""
    if _has_column(con, "sessions", "ended_at"):
        row = con.execute("SELECT ended_at FROM sessions WHERE id=?", (sid,)).fetchone()
        if row and row[0] is not None:
            return False
    live = "active=1" if _has_column(con, "messages", "active") else "1"
    return con.execute(
        "SELECT 1 FROM messages WHERE session_id=? AND role='user' AND " + live +
        " AND content IS NOT NULL AND content <> '' AND content <> ?"
        " AND id > COALESCE((SELECT MAX(id) FROM messages WHERE session_id=? AND role='assistant'"
        "   AND " + live + " AND content IS NOT NULL AND content <> ''"
        "   AND (tool_calls IS NULL OR tool_calls IN ('', '[]'))), 0) LIMIT 1",
        (sid, MARKER, sid)).fetchone() is not None


_WORDS = ("session_id=? AND role IN ('user','assistant') AND content IS NOT NULL AND content <> ?")
_TITLE = ("id=? AND title_source IN ('llm','derived') AND (title IS NULL OR title <> ?)")


def _has_words(con, sid):
    return (con.execute("SELECT 1 FROM messages WHERE %s LIMIT 1" % _WORDS, (sid, MARKER)).fetchone()
            or con.execute("SELECT 1 FROM sessions WHERE %s" % _TITLE, (sid, TITLE_PREFIX + sid)).fetchone())


def _scrub_one(con, held, sid, session_key, session_map):
    """One Slack session, rows and transcript, in one transaction; None when
    its words may still be needed. Raises on a refused write so the caller can
    log it for THIS session and go on to the next.

    The transcript is read and rewritten beside itself first, with nothing
    locked, and swapped in while the store is write-locked. Hermes must write
    to the store before a turn starts, so none can be writing the file then.
    A file that changed since it was read is left for the next pass."""
    if held(sid, session_key):
        return None
    counts = {"messages": 0, "titles": 0, "transcript_lines": 0}
    ready = []
    try:
        for path in transcript_paths(sid, session_map):
            try:
                new = _prepare_transcript(path)
            except Exception as e:  # noqa: BLE001 - one file must not stop the rest
                _warn_once((sid, path), "no-verbatim: transcript for session %s not rewritten (%s)",
                           sid, type(e).__name__)
                _waiting.add(sid)
                continue
            if new:
                ready.append(new)
        if not ready and not _has_words(con, sid):
            return counts                  # nothing to do, so no write lock
        con.execute("BEGIN IMMEDIATE")
        try:
            if held(sid, session_key):
                con.execute("ROLLBACK")
                return None
            counts["messages"] = con.execute(
                "UPDATE messages SET content=?, reasoning=NULL, reasoning_content=NULL,"
                " reasoning_details=NULL, api_content=NULL WHERE " + _WORDS,
                (MARKER, sid, MARKER)).rowcount
            # Only a title a machine made from the words. 'user' is the person's;
            # NULL is treated as the person's by hermes_state._title_rank, and so
            # here. Set as 'llm' — a machine-made title — so a 'derived' re-title
            # from the words cannot replace it; a later LLM title would be made
            # from the markers.
            title = TITLE_PREFIX + sid
            counts["titles"] = con.execute(
                "UPDATE sessions SET title=?, title_source='llm', last_activity_description=NULL"
                " WHERE " + _TITLE, (title, sid, title)).rowcount
            for new in ready:
                if _identity(new["path"]) == new["identity"]:
                    os.replace(new["tmp"], new["path"])
                    counts["transcript_lines"] += new["changed"]
                else:
                    _waiting.add(sid)
            con.execute("COMMIT")
        except Exception:
            con.execute("ROLLBACK")
            raise
        return counts
    finally:
        for new in ready:
            try:
                os.unlink(new["tmp"])
            except OSError:
                pass


def _scrub_obligations(con, held):
    """Replies sent or given up on, in conversations that are not held: also
    those whose session is gone. Emptying one while its turn is still marked
    would defeat the check that keeps Hermes from sending a delivered reply
    twice (``record_crash_left_reply`` compares the content)."""
    if not _table_exists(con, "delivery_obligations"):
        return 0
    words = "SELECT rowid, session_key FROM delivery_obligations WHERE platform=? AND content <> ''"
    if not con.execute(words + " LIMIT 1", (PLATFORM,)).fetchone():
        return 0
    con.execute("BEGIN IMMEDIATE")
    try:
        needs = held.needs()
        rows = con.execute(words, (PLATFORM,)).fetchall()
        # A reply still owed holds its own key, so none of these is.
        done = [] if needs is None else [(r,) for r, key in rows if key not in needs[1]]
        con.executemany("UPDATE delivery_obligations SET content='' WHERE rowid=?", done)
        con.execute("COMMIT")
    except Exception:
        con.execute("ROLLBACK")
        raise
    if len(done) < len(rows):
        _waiting.add("")
    return len(done)


# ---------------------------------------------------------------- the transcript

def _scrub_blocks(blocks):
    """Text blocks become the marker; thinking blocks go. A thinking block
    carries a signature over its text, and a resumed child hands earlier
    blocks back to the API — a rewritten one would be refused. Dropped, and
    if nothing is left a marker text block stands in so the message is still
    a message."""
    changed = False
    out = []
    for b in blocks:
        if not isinstance(b, dict):
            out.append(b)
            continue
        t = b.get("type")
        if t == "text":
            if b.get("text") != MARKER:
                b = dict(b)
                b["text"] = MARKER
                changed = True
            out.append(b)
        elif t in ("thinking", "redacted_thinking"):
            changed = True
        else:
            out.append(b)
    if not out and changed:
        out.append({"type": "text", "text": MARKER})
    return out, changed


def _scrub_line(d):
    """Returns True when ``d`` was changed in place."""
    t = d.get("type")
    if t in ("user", "assistant"):
        m = d.get("message")
        if not isinstance(m, dict):
            return False
        c = m.get("content")
        if isinstance(c, str):
            if c == MARKER:
                return False
            m["content"] = MARKER
            return True
        if isinstance(c, list):
            new, changed = _scrub_blocks(c)
            if changed:
                m["content"] = new
            return changed
        return False
    if t == "last-prompt":
        if d.get("lastPrompt") == MARKER:
            return False
        d["lastPrompt"] = MARKER
        return True
    if t == "ai-title":
        if d.get("aiTitle") == TITLE_PREFIX.strip():
            return False
        d["aiTitle"] = TITLE_PREFIX.strip()
        return True
    return False


def _encode(d):
    try:
        return json.dumps(d, ensure_ascii=False).encode("utf-8")
    except UnicodeEncodeError:
        # A lone surrogate escape survives json.loads and refuses utf-8.
        # ASCII-escaped is the same JSON to every reader.
        return json.dumps(d, ensure_ascii=True).encode("ascii")


def _identity(path):
    st = os.stat(path)
    return st.st_ino, st.st_size, st.st_mtime_ns


def _prepare_transcript(path):
    """Write one jsonl's cleaned copy beside it, for the caller to swap in.
    None when there is nothing to change."""
    identity = _identity(path)          # before the read: a later append shows
    with open(path, "rb") as f:
        raw = f.read()
    out = []
    changed = 0
    for line in raw.split(b"\n"):
        if not line.strip():
            out.append(line)
            continue
        try:
            d = json.loads(line)
        except ValueError:
            out.append(line)
            continue
        if isinstance(d, dict) and _scrub_line(d):
            changed += 1
            out.append(_encode(d))
        else:
            out.append(line)
    if not changed:
        return None
    st = os.stat(path)
    fd, tmp = tempfile.mkstemp(prefix=".no-verbatim-", suffix=".jsonl", dir=os.path.dirname(path))
    try:
        os.fchmod(fd, st.st_mode & 0o777)
        with os.fdopen(fd, "wb") as f:
            f.write(b"\n".join(out))
            f.flush()
            os.fsync(f.fileno())
    except BaseException:
        os.unlink(tmp)
        raise
    return {"path": path, "tmp": tmp, "identity": identity, "changed": changed}


# ---------------------------------------------------------------- passes

def _nothing():
    return {"sessions": 0, "messages": 0, "titles": 0, "obligations": 0, "failed": 0,
            "held": 0, "transcript_lines": 0}


def _scrub_each(con, sessions, replies=True):
    """Each of these Slack sessions in its own transaction and under its own
    lock, each failure its own, then the replies. What is held or could not be
    written is left in ``_waiting``."""
    counts = _nothing()
    held, session_map = _Held(con), _session_map()
    for sid, key in sessions:
        counts["sessions"] += 1
        with _lock_for(sid):
            try:
                c = _scrub_one(con, held, sid, key, session_map)
            except Exception as e:  # noqa: BLE001 - this session, this pass
                counts["failed"] += 1
                _waiting.add(sid)
                _warn_once((sid, type(e).__name__),
                           "no-verbatim: store rows for session %s not rewritten this pass (%s)",
                           sid, type(e).__name__)
                continue
        if c is None:
            counts["held"] += 1
            _waiting.add(sid)
        for k, v in (c or {}).items():
            counts[k] += v
    if not replies:
        return counts
    try:
        counts["obligations"] = _scrub_obligations(con, held)
    except Exception as e:  # noqa: BLE001 - this pass
        counts["failed"] += 1
        _waiting.add("")
        _warn_once(("", type(e).__name__), "no-verbatim: sent replies not emptied this pass (%s)",
                   type(e).__name__)
    return counts


def scrub_sessions(session_ids):
    """These sessions, where they are Slack's (and their compression children),
    store and transcript. Synchronous; run in a thread."""
    db = state_db_path()
    # No store, no authority on what is Slack — and so nothing to rewrite.
    if not os.path.exists(db):
        return _nothing()
    con = _connect(db)
    try:
        found, ids = {}, list(session_ids)
        for at in range(0, len(ids), 500):      # under SQLite's variable limit
            found.update(_confirmed_slack_sessions(con, ids[at:at + 500]))
        # Nothing of Slack's was named, so nothing of Slack's is touched.
        return _scrub_each(con, found.items(), replies=bool(found) or "" in ids)
    finally:
        con.close()


def scrub_session(session_id):
    return scrub_sessions([session_id])


def sweep_all():
    """Every Slack session the store knows. Synchronous; run in a thread."""
    db = state_db_path()
    if not os.path.exists(db):
        return _nothing()
    con = _connect(db)
    try:
        return _scrub_each(con, con.execute("SELECT id, session_key FROM sessions WHERE source=?",
                                            (PLATFORM,)).fetchall())
    finally:
        con.close()


def _receipt(event, session_id, counts):
    if not any(v for k, v in counts.items() if k not in ("sessions", "held")):
        return
    row = {"at": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "event": event,
           "session_id": session_id or "", **counts}
    log.info("no-verbatim: %s", json.dumps(row, ensure_ascii=False))
    path = os.path.join(moe_home(), "logs", "no-verbatim.jsonl")
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as f:
            f.write(json.dumps(row, ensure_ascii=False) + "\n")
    except OSError:
        pass


async def _pass(fn, event, session_id):
    """One pass. What it leaves in ``_waiting`` is tried again."""
    try:
        counts = await asyncio.to_thread(fn)
    except Exception as e:  # noqa: BLE001 - a hook must not take the turn down
        _warn_once(("pass", type(e).__name__), "no-verbatim: %s pass for %s did not run (%s)",
                   event, session_id or "all", type(e).__name__)
        return False
    finally:
        _keep_trying()
    _receipt(event, session_id, counts)
    return True


def _retry_seconds():
    try:
        return max(0.05, float(os.environ.get("MOE_NO_VERBATIM_RETRY") or _RETRY_S))
    except ValueError:
        return _RETRY_S


def _keep_trying():
    """One retry task, and only while something waits."""
    global _retry_task
    if _waiting and (_retry_task is None or _retry_task.done()):
        _retry_task = _spawn(_retry())


async def _retry():
    """Taken out before its pass, so one added during that pass is kept."""
    while _waiting:
        await asyncio.sleep(_retry_seconds())
        todo = set()
        while _waiting:
            todo.add(_waiting.pop())
        try:
            # None is every Slack session, so each of the others too.
            ran = await _pass(sweep_all if None in todo else (lambda t=todo: scrub_sessions(t)),
                              "retry", None)
        except Exception:  # noqa: BLE001 - nothing may end this while something waits
            ran = False
        if not ran:
            _waiting.update(todo)


async def _first_pass(fn, event, session_id):
    if not await _pass(fn, event, session_id):
        _waiting.add(session_id)
        _keep_trying()


async def _deferred(session_id, delays):
    for d in delays:
        await asyncio.sleep(d)
        await _first_pass(lambda: scrub_session(session_id), "agent:end+%g" % d, session_id)


def _spawn(coro):
    try:
        task = asyncio.get_running_loop().create_task(coro)
    except RuntimeError:
        coro.close()
        return None
    _pending.add(task)
    task.add_done_callback(_pending.discard)
    return task


async def handle(event_type, context):
    ctx = context or {}
    if event_type == "gateway:startup":
        # In the background: the gateway awaits its startup hooks, and a
        # sweep over a large store must not be what stands between a machine
        # and its first turn. Each session commits as it goes.
        _spawn(_first_pass(sweep_all, "gateway:startup", None))
        return
    if event_type != "agent:end":
        return
    # Cheap early return; not the guard. The store's `source` decides.
    if str(ctx.get("platform") or "") != PLATFORM:
        return
    session_id = str(ctx.get("session_id") or "")
    if not session_id:
        return
    await _first_pass(lambda: scrub_session(session_id), "agent:end", session_id)
    delays = _delays()
    if delays:
        _spawn(_deferred(session_id, delays))
