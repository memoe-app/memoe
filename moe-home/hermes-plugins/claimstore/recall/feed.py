"""The ledger → the recall index (docs/RECALL.md, slice A2).

The index is a cache of the ledger and nothing else. Every pass looks at the
records it has not seen, works out which conversations they touch, and
rebuilds just those conversations' units from the ledger as it now stands:

* a ``turn`` — the conversation it belongs to is rebuilt, so a reply that
  arrived after its question joins the question's round;
* a ``thread.delete`` — the thread's units go, and only turns written after
  the deletion (the person carried on talking in it) come back;
* a ``chat.memory`` — "Don't remember this chat": turns said while it was on
  are never indexed, on whichever device said them.

Nothing is read that the device holds no key for; a turn whose key was
destroyed (a deleted thread) cannot be opened and so cannot be indexed.

Pure: it is handed the records, a key lookup and a turn reader, so the tests
drive it with plain dicts and the provider with its own ledger copy.
"""

from __future__ import annotations

import hashlib
import logging
import time
from datetime import datetime
from typing import Any, Callable, Dict, Iterable, List, Optional, Sequence, Set, Tuple

from . import index as _index
from . import text as _text

logger = logging.getLogger(__name__)

#: Bumped whenever what a unit holds for the same records changes (chunking,
#: cleaning). An index built by another version is emptied and rebuilt from
#: the ledger, because unit ids follow the records, not the text.
FEED_VERSION = "1"

KIND_TURN = "turn"
KIND_THREAD_DELETE = "thread.delete"
KIND_CHAT_MEMORY = "chat.memory"
KIND_CLAIM = "claim"
#: A conversation that could not be read whole (no key yet, or a turn no key
#: opens) is tried again, but not on every pass: at most this often.
RETRY_S = 600.0
#: Where claims live in the index: one pseudo-conversation, rebuilt whole.
CLAIMS_THREAD = "moe:claims"
RESERVED_PREFIX = "moe:"

#: How the ledger names the two speakers (moeledger.threadcrypto).
ROLE_YOU = "you"
ROLE_MOE = "moe"


def epoch(stamp: Any) -> Optional[float]:
    if not isinstance(stamp, str) or not stamp:
        return None
    try:
        return datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def _body(record: Dict[str, Any]) -> Dict[str, Any]:
    body = record.get("body")
    return body if isinstance(body, dict) else {}


def _thread(record: Dict[str, Any]) -> str:
    value = _body(record).get("thread")
    return value if isinstance(value, str) else ""


def side(device: Any) -> str:
    return "mac" if str(device or "").startswith("mac-") else "away"


class Marks(object):
    """Every chat's "Don't remember" history, read from ``chat.memory``.

    A "Don't remember" covers the chat from its start up to the moment it is
    turned off again — not only what is said after it. That is what a person
    marking a chat means, it is what the carry-over of an old mark does, and
    it does not hang on two devices' clocks agreeing about one instant:
    whatever was said before the latest "Don't remember" stays out."""

    def __init__(self, records: Iterable[Dict[str, Any]]) -> None:
        self._by_chat: Dict[str, List[Tuple[float, bool]]] = {}
        for r in records:
            if r.get("kind") != KIND_CHAT_MEMORY:
                continue
            body = _body(r)
            chat, remember = body.get("chat"), body.get("remember")
            if not isinstance(chat, str) or not isinstance(remember, bool):
                continue
            when = epoch(body.get("from")) if "from" in body else None
            if when is None:
                when = epoch(r.get("at"))
            if when is None:
                # A mark whose time cannot be read covers the whole chat:
                # the unreadable value must not take the "remembered" branch.
                when = float("-inf")
            self._by_chat.setdefault(chat, []).append((when, remember))
        for marks in self._by_chat.values():
            # Stable: two marks at one instant keep ledger order, the later wins.
            marks.sort(key=lambda m: m[0])

    def chats(self) -> Set[str]:
        return set(self._by_chat)

    def remembered(self, chat: str, at: Optional[float]) -> bool:
        marks = self._by_chat.get(chat)
        if not marks:
            return True
        forgets = [t for t, remember in marks if not remember]
        if not forgets:
            return True
        last_forget = forgets[-1]
        later = [t for t, remember in marks if remember and t > last_forget]
        if not later or at is None:
            # Still marked, or a turn with no readable time: not remembered.
            return False
        return at >= later[0]


def _survivors(turns: List[Dict[str, Any]], deletes: List[Dict[str, Any]],
               sequence: Sequence[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """The turns still in the thread: those written after its last deletion
    and that saw it (claimstore.store.causally_after), or all of them when it
    was never deleted."""
    if not deletes:
        return turns
    from ..store import causally_after
    last = deletes[-1]
    after = causally_after(last, sequence)
    return [t for t in turns if t.get("id") in after]


class Feed(object):
    """Keeps one :class:`~recall.index.Index` level with one ledger."""

    def __init__(self, index: "_index.Index",
                 key_for: Callable[[str], Optional[bytes]],
                 read_turn: Callable[[Dict[str, Any], Optional[bytes]], Any],
                 clean_user: Optional[Callable[[str], str]] = None,
                 claims: Optional[Callable[[], Sequence[Tuple[str, str, float]]]] = None) -> None:
        self.index = index
        #: The facts the per-turn learner already keeps (claims, docs/RECALL.md
        #: "Facts"): ``(claim id, text, when asserted)`` for every live one.
        #: Indexed as ``fact`` units, so a dated fact is found beside the
        #: conversation it came from — at no model call of recall's own.
        self.claims = claims
        self._retry_at: Dict[str, float] = {}     # chat → monotonic time of its next try
        self.key_for = key_for
        self.read_turn = read_turn
        #: The person's words out of a turn as Moe sent it: a turn some
        #: surfaces record with Moe's own wrapper around it (the Now line,
        #: "# Before you answer"), which is not something the person said.
        self.clean_user = clean_user

    def catch_up(self, records: Sequence[Dict[str, Any]], *, deadline: Optional[float] = None
                 ) -> Dict[str, int]:
        """Index what ``records`` (every record, in ledger order) holds that
        the index has not seen. Stops between conversations once past
        ``deadline`` (monotonic seconds) and picks up there next time."""
        fed = self.index.fed_ids()
        fresh = [r for r in records if isinstance(r.get("id"), str) and r["id"] not in fed]
        stats = {"records": len(fresh), "threads": 0, "units": 0, "removed": 0, "deferred": 0}
        if not fresh:
            return stats
        touched: Dict[str, List[str]] = {}
        claim_ids = [r["id"] for r in fresh if r.get("kind") == KIND_CLAIM]
        if claim_ids and self.claims is not None:
            if deadline is None or time.monotonic() <= deadline:
                self._index_claims(stats)
                self.index.mark_fed(claim_ids)
            else:
                stats["deferred"] += 1
        for r in fresh:
            kind = r.get("kind")
            if kind in (KIND_TURN, KIND_THREAD_DELETE):
                chat = _thread(r)
            elif kind == KIND_CHAT_MEMORY:
                chat = _body(r).get("chat")
            else:
                chat = None
            if isinstance(chat, str) and chat and not chat.startswith(RESERVED_PREFIX):
                touched.setdefault(chat, []).append(r["id"])
        # Records that touch no conversation are seen once and never again.
        chats_ids = {i for ids in touched.values() for i in ids}
        if self.claims is not None:
            chats_ids |= set(claim_ids)         # fed above, or deferred to the next pass
        self.index.mark_fed([r["id"] for r in fresh if r["id"] not in chats_ids])
        if not touched:
            return stats
        marks = Marks(records)
        # A deletion or a "Don't remember" among what arrived: what they take
        # out must leave the disk too (Index.purge), not just the index.
        privacy = any(r.get("kind") in (KIND_THREAD_DELETE, KIND_CHAT_MEMORY) for r in fresh)
        by_thread: Dict[str, Tuple[List[Dict[str, Any]], List[Dict[str, Any]]]] = {}
        for r in records:
            kind = r.get("kind")
            if kind not in (KIND_TURN, KIND_THREAD_DELETE):
                continue
            t = _thread(r)
            if t in touched:
                entry = by_thread.setdefault(t, ([], []))
                (entry[0] if kind == KIND_TURN else entry[1]).append(r)
        for chat, ids in touched.items():
            if deadline is not None and time.monotonic() > deadline:
                stats["deferred"] += 1
                continue
            if self._retry_at.get(chat, 0.0) > time.monotonic() and not privacy:
                stats["waiting"] = stats.get("waiting", 0) + 1
                continue
            turns, deletes = by_thread.get(chat, ([], []))
            units, unread = self._units(chat, _survivors(turns, deletes, records), marks)
            if units is None:
                # No key opens it. Nothing that was indexed from it stays: on
                # Away a deleted thread's key is destroyed for good, and the
                # thread carried on after the delete must not keep the words
                # from before it. Not marked seen, so it is tried again — a
                # key can arrive after its turns.
                stats["nokey"] = stats.get("nokey", 0) + 1
                units = []
            added, removed = self.index.replace_thread(chat, units)
            stats["threads"] += 1
            stats["units"] += added
            stats["removed"] += removed
            if unread:                      # -1: no key at all; >0: turns no key opened
                # Some of it could not be opened yet: try again later.
                self._retry_at[chat] = time.monotonic() + RETRY_S
                stats["unread"] = stats.get("unread", 0) + max(unread, 0)
                continue
            self._retry_at.pop(chat, None)
            self.index.mark_fed(ids)
        if privacy and stats["removed"]:
            self.index.purge()
            stats["purged"] = 1
        return stats

    def _index_claims(self, stats: Dict[str, int]) -> None:
        units = []
        for cid, words, at in self.claims() or []:
            if not isinstance(words, str) or not words.strip():
                continue
            units.append(_index.Unit(id="c:" + str(cid), kind="fact", text="Fact: " + words.strip(),
                                     at=float(at or time.time()), thread=CLAIMS_THREAD,
                                     sources=[str(cid)], origin="memory"))
        added, removed = self.index.replace_thread(CLAIMS_THREAD, units)
        stats["units"] += added
        stats["removed"] += removed
        if removed:
            # A retracted fact ("forget that") leaves the disk too.
            self.index.purge()

    def _units(self, chat: str, turns: List[Dict[str, Any]], marks: Marks
               ) -> Tuple[Optional[List["_index.Unit"]], int]:
        """``(the chat's units, how many turns no key opened)``; the units are
        None, and the count -1, when this device holds no key for it at all."""
        if not turns:
            return [], 0
        found = self.key_for(chat)
        keys = [found] if isinstance(found, (bytes, bytearray)) else [k for k in (found or []) if k]
        if not keys:
            return None, -1
        unread = 0
        read: List[Tuple[Dict[str, Any], _text.Turn, Optional[float]]] = []
        for r in turns:
            turn = None
            for key in keys:            # every key that may open it (§15.1)
                turn = self.read_turn(_body(r), key)
                if turn is not None:
                    break
            if turn is None:
                unread += 1
                continue
            role = getattr(turn, "role", None)
            words = getattr(turn, "text", None)
            if role not in (ROLE_YOU, ROLE_MOE) or not isinstance(words, str) or not words.strip():
                continue
            if role == ROLE_YOU and self.clean_user is not None:
                try:
                    words = self.clean_user(words) or ""
                except Exception:  # noqa: BLE001 — an unreadable wrapper keeps the words as said
                    pass
                if not words.strip():
                    continue
            at = epoch(_body(r).get("at")) or epoch(r.get("at"))
            if not marks.remembered(chat, at):
                continue
            read.append((r, _text.Turn("user" if role == ROLE_YOU else "assistant", words), at))
        units: List[_index.Unit] = []
        # Rounds: a person's turn and the replies after it.
        groups: List[List[Tuple[Dict[str, Any], _text.Turn, Optional[float]]]] = []
        for item in read:
            if item[1].role == "user" or not groups:
                groups.append([item])
            else:
                groups[-1].append(item)
        for group in groups:
            ids = [g[0]["id"] for g in group]
            at = next((g[2] for g in group if g[2] is not None), None) or time.time()
            digest = hashlib.sha1("\n".join(ids).encode("utf-8")).hexdigest()[:10]
            origin = side(group[0][0].get("device"))
            for piece in _text.chunk_round([g[1] for g in group]):
                units.append(_index.Unit(
                    id="t:%s:%s:%d" % (ids[0], digest, piece.part), kind="chunk",
                    text=piece.text, at=at, thread=chat, sources=ids, origin=origin))
        return units, unread
