"""Recall's feed: the ledger is the source, the index follows it (docs/RECALL.md A2).

Turns are sealed with moeledger's own threadcrypto, the way the app seals
them, so the feed is tested against the real body shape and the real reader.
"""

import pytest

from claimstore.recall import embed, feed, index
from moeledger import threadcrypto

T0 = 1_800_000_000.0


def stamp(epoch):
    from datetime import datetime, timezone
    return datetime.fromtimestamp(epoch, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")


class Ledger(object):
    """A ledger written by one device: each record names the one before it."""

    def __init__(self, device="mac-test"):
        self.device = device
        self.records = []
        self.keys = {}
        self.n = 0

    def _append(self, kind, body, at):
        self.n += 1
        rec = {"id": "r%03d" % self.n, "kind": kind, "at": stamp(at), "device": self.device,
               "seq": self.n, "after": [], "body": body}
        if self.records:
            rec["prev"] = self.records[-1]["id"]
        self.records.append(rec)
        return rec

    def turn(self, thread, role, text, at):
        key = self.keys.setdefault(thread, threadcrypto.mint_key())
        body = threadcrypto.turn_body(thread, stamp(T0), "turn-%d" % (self.n + 1), role,
                                      stamp(at), text, key)
        return self._append("turn", body, at)

    def delete(self, thread, at):
        self.keys.pop(thread, None)            # Delete destroys the key
        return self._append("thread.delete", {"thread": thread}, at)

    def mark(self, chat, remember, at, frm=None):
        body = {"chat": chat, "remember": remember}
        if frm is not None:
            body["from"] = stamp(frm)
        return self._append("chat.memory", body, at)

    def other(self, at):
        return self._append("document", {"name": "persona"}, at)


@pytest.fixture
def setup(tmp_path):
    led = Ledger()
    ix = index.Index(tmp_path / "index.sqlite", embedder=embed.HashEmbedder(32))
    f = feed.Feed(ix, key_for=lambda t: led.keys.get(t), read_turn=threadcrypto.read_turn)
    yield led, ix, f
    ix.close()


def ix_dir(ix):
    from pathlib import Path
    return Path(ix.path).parent


def texts(ix):
    return sorted(r[0] for r in ix._db.execute("SELECT text FROM units"))


def test_a_round_is_indexed_and_the_late_reply_joins_its_question(setup):
    led, ix, f = setup
    led.turn("A", "you", "my passport number ends in 4471", T0)
    f.catch_up(led.records)
    assert texts(ix) == ["User: my passport number ends in 4471"]
    led.turn("A", "moe", "Noted, ends in 4471.", T0 + 5)
    stats = f.catch_up(led.records)
    assert texts(ix) == ["User: my passport number ends in 4471\nAssistant: Noted, ends in 4471."]
    assert stats["removed"] == 1 and stats["units"] == 1
    hits = ix.search("passport number", now=T0 + 10)
    assert hits[0].thread == "A"


def test_a_second_pass_with_nothing_new_does_nothing(setup):
    led, ix, f = setup
    led.turn("A", "you", "hello there friend", T0)
    led.other(T0 + 1)
    f.catch_up(led.records)
    assert f.catch_up(led.records) == {"records": 0, "threads": 0, "units": 0,
                                       "removed": 0, "deferred": 0}


def test_a_deleted_thread_leaves_the_index(setup):
    led, ix, f = setup
    led.turn("A", "you", "the surprise party is on Friday", T0)
    led.turn("B", "you", "buy oat milk", T0 + 1)
    f.catch_up(led.records)
    led.delete("A", T0 + 2)
    f.catch_up(led.records)
    assert texts(ix) == ["User: buy oat milk"]
    assert all(h.thread != "A" for h in ix.search("surprise party", now=T0 + 3))
    ix.close()
    raw = b"".join(p.read_bytes() for p in ix_dir(ix).iterdir() if p.is_file())
    assert b"surprise" not in raw, "a deleted conversation's words left the file"


def test_talking_in_a_deleted_thread_again_brings_back_only_the_new_words(setup):
    led, ix, f = setup
    led.turn("A", "you", "old secret words", T0)
    f.catch_up(led.records)
    led.delete("A", T0 + 1)
    led.turn("A", "you", "fresh start words", T0 + 2)
    f.catch_up(led.records)
    assert texts(ix) == ["User: fresh start words"]


def test_dont_remember_covers_the_chat_up_to_where_it_was_turned_off(setup):
    """Everything said before the latest "Don't remember" stays out — not
    only what came after it — and what is said once it is off again is in."""
    led, ix, f = setup
    led.turn("A", "you", "before the mark", T0)
    led.mark("A", False, T0 + 1)
    led.turn("A", "you", "during the mark", T0 + 2)
    led.mark("A", True, T0 + 3)
    led.turn("A", "you", "after the mark", T0 + 4)
    f.catch_up(led.records)
    got = texts(ix)
    assert not any("before the mark" in t for t in got)
    assert not any("during the mark" in t for t in got)
    assert any("after the mark" in t for t in got)


def test_turning_dont_remember_on_takes_out_what_was_already_indexed(setup):
    led, ix, f = setup
    led.turn("A", "you", "said earlier in the chat", T0)
    f.catch_up(led.records)
    assert texts(ix)
    led.mark("A", False, T0 + 50)
    f.catch_up(led.records)
    assert texts(ix) == []


def test_a_mark_does_not_depend_on_two_clocks_agreeing(setup):
    """The other device's clock runs ahead: its turn is stamped after the
    mark. Still out, because the chat is still marked."""
    led, ix, f = setup
    led.mark("A", False, T0)
    led.turn("A", "you", "from a device whose clock is fast", T0 + 3600)
    f.catch_up(led.records)
    assert texts(ix) == []


def test_a_mark_arriving_later_removes_turns_it_covers(setup):
    """The carry-over: a back-dated mark (``from``) for a chat already
    indexed takes the chat's words out on the next pass."""
    led, ix, f = setup
    led.turn("A", "you", "private words here", T0)
    f.catch_up(led.records)
    assert texts(ix)
    led.mark("A", False, T0 + 100, frm=T0 - 1)
    f.catch_up(led.records)
    assert texts(ix) == []


def test_an_unreadable_mark_time_covers_the_whole_chat(setup):
    led, ix, f = setup
    led.turn("A", "you", "words in a marked chat", T0)
    rec = led.mark("A", False, T0 + 1)
    rec["at"] = "not a time"
    f.catch_up(led.records)
    assert texts(ix) == []


def test_a_mark_with_a_non_boolean_value_is_ignored_not_read_as_remember(setup):
    m = feed.Marks([{"kind": "chat.memory", "at": stamp(T0),
                     "body": {"chat": "A", "remember": "false"}}])
    assert m.chats() == set()


def test_no_key_no_index_until_the_key_arrives(setup, monkeypatch):
    monkeypatch.setattr(feed, "RETRY_S", 0.0)      # the retry's wait is its own test
    led, ix, f = setup
    led.turn("A", "you", "sealed away for now", T0)
    held = dict(led.keys)
    led.keys.clear()
    assert f.catch_up(led.records).get("nokey") == 1
    assert texts(ix) == []
    led.keys.update(held)                 # sealed to this device later
    f.catch_up(led.records)
    assert texts(ix) == ["User: sealed away for now"]


def test_reserved_ids_are_not_conversations(setup):
    led, ix, f = setup
    led._append("turn", {"thread": "moe:memory", "role": "you", "text": "x",
                         "turn_id": "t", "at": stamp(T0)}, T0)
    assert f.catch_up(led.records)["threads"] == 0


def test_a_deadline_defers_and_the_next_pass_finishes(setup):
    led, ix, f = setup
    for i in range(5):
        led.turn("T%d" % i, "you", "thread number %d words" % i, T0 + i)
    stats = f.catch_up(led.records, deadline=0.0)       # already past
    assert stats["deferred"] == 5 and texts(ix) == []
    stats = f.catch_up(led.records)
    assert stats["threads"] == 5 and len(texts(ix)) == 5


def test_units_carry_their_side_and_ledger_sources(setup):
    led, ix, f = setup
    r = led.turn("A", "you", "from the mac", T0)
    f.catch_up(led.records)
    origin, sources = ix._db.execute("SELECT origin, sources FROM units").fetchone()
    assert origin == "mac" and r["id"] in sources


def test_a_thread_no_key_opens_keeps_nothing_it_had(setup):
    """Away: the person deleted the thread on the Mac and carried on in it.
    Away's key for it is destroyed for good, so the new turns cannot be read
    — and what was indexed before the delete must not stay searchable."""
    led, ix, f = setup
    led.turn("A", "you", "the surprise party is at Dana's", T0)
    f.catch_up(led.records)
    assert texts(ix)
    key = led.keys["A"]
    led.delete("A", T0 + 10)
    led.keys["A"] = key                         # the sender's new turn, sealed
    led.turn("A", "you", "carrying on after the delete", T0 + 20)
    led.keys.pop("A")                           # …with a key this device never gets
    stats = f.catch_up(led.records)
    assert stats.get("nokey") == 1
    assert texts(ix) == []
    assert all(h.thread != "A" for h in ix.search("surprise party", now=T0 + 30))


def test_a_turn_no_key_opens_is_tried_again_later_not_every_pass(setup, monkeypatch):
    led, ix, f = setup
    led.turn("A", "you", "first words", T0)
    old = led.keys["A"]
    led.keys["A"] = feed_key = threadcrypto.mint_key()        # sealed to a key not here yet
    led.turn("A", "you", "sealed to the newer key", T0 + 1)
    led.keys["A"] = old
    stats = f.catch_up(led.records)
    assert stats.get("unread") == 1
    assert texts(ix) == ["User: first words"]
    assert f.catch_up(led.records).get("waiting") == 1          # not rebuilt on every pass
    monkeypatch.setattr(feed, "RETRY_S", 0.0)
    f._retry_at.clear()
    led.keys["A"] = [old, feed_key]                             # the key arrives
    f.catch_up(led.records)
    assert sorted(texts(ix)) == ["User: first words", "User: sealed to the newer key"]
    assert f.catch_up(led.records)["records"] == 0              # and now it is seen
