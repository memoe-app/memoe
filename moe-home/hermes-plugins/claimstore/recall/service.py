"""Recall as the provider runs it: one index, fed in the background, asked on
the reply path (docs/RECALL.md, slice A2).

* **Feeding never sits in front of a reply.** ``poke()`` wakes one daemon
  thread that catches the index up with the ledger, in slices of a few
  seconds; ``sync_turn`` and session start poke it.
* **Asking is bounded.** ``block()`` runs the keyword arms always and the
  vector arm only when the embedder is already loaded — a cold model is
  loaded by the worker, never by a question — and returns "" on any failure.
* **The embedder is optional and unloads when idle**, so an 8 GB Mac holds the
  model only while someone is talking to Moe.

Off means off: ``enabled`` false (Background thinking off, or recall turned
off) and nothing is fed, embedded or searched.
"""

from __future__ import annotations

import logging
import threading
import time
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Sequence

from . import embed as _embed
from . import feed as _feed
from . import index as _index
from . import meetings as _meetings
from . import text as _text

logger = logging.getLogger(__name__)

#: A feed slice: how long the worker holds the index before letting a search in.
SLICE_S = 3.0
#: The embedder is dropped after this long with no search and no feeding.
IDLE_UNLOAD_S = 600.0
#: A model that would not load is tried again no sooner than this.
RETRY_LOAD_S = 3600.0
#: Passages embedded per worker slice, for units added while no model was loaded.
EMBED_BATCH = 64
#: What a prefetch block may cost the prompt.
BLOCK_TOKENS = 1200
#: The automatic block's floor on the additive score (index.FUSION). Set on
#: 491 passages found for 100 of the owner's real messages (2026-12-25),
#: labelled helpful or not by the cheapest model: at 0.6 the block shows 22%
#: fewer passages, 61% of them helpful against 55%, and keeps 86% of the
#: helpful ones. The scores separate helpful from not only weakly — 0.8
#: reaches 71% helpful but keeps 44% — so the floor is modest; it is there
#: for the turn where nothing in memory is about what was said.
#: scripts/recall-eval/real_turns.py reproduces it.
BLOCK_FLOOR = 0.6
#: Hits considered before packing.
SEARCH_LIMIT = 12
#: What the moe_recall tool may return: the block LongMemEval measures
#: (docs/RECALL.md, "What the bake-off settled"): the best 80, the first six
#: whole and the rest with Moe's replies cut (index.select).
TOOL_TOKENS = 6000
TOOL_LIMIT = 80
#: Spreading hits across conversations (index.search per_thread) measured
#: worse end to end — 58% against 77% answered on 101 questions — because
#: it hid the second and third passage of an answer inside one conversation.
#: Kept as a knob, off.
PER_THREAD = 0


class Service(object):

    def __init__(self, path: Path, *,
                 records: Callable[[], Sequence[Dict[str, Any]]],
                 key_for: Callable[[str], Optional[bytes]],
                 read_turn: Callable[[Dict[str, Any], Optional[bytes]], Any],
                 load_embedder: Optional[Callable[[], Any]] = None,
                 enabled: Callable[[], bool] = lambda: True,
                 clean_user: Optional[Callable[[str], str]] = None,
                 claims: Optional[Callable[[], Sequence[Any]]] = None,
                 meetings: Optional[Path] = None) -> None:
        self.path = Path(path)
        self._records = records
        self._load_embedder = load_embedder
        self._enabled = enabled
        self._meetings = Path(meetings) if meetings else None
        self.index = _index.Index(self.path)
        self.feed = _feed.Feed(self.index, key_for=key_for, read_turn=read_turn,
                               clean_user=clean_user, claims=claims)
        self._wake = threading.Event()
        self._stop = threading.Event()
        self._last_use = time.monotonic()
        self._embed_state = "none"      # none | loading | loaded | failed:<why>
        self._failed_at = 0.0
        self._thread: Optional[threading.Thread] = None
        self._loader: Optional[threading.Thread] = None
        self.last_stats: Dict[str, Any] = {}

    # -------------------------------------------------------------- worker --

    def start(self) -> None:
        """Become the index's feeder. Only a feeder rebuilds an index another
        version of the feed wrote; a process that only searches leaves it."""
        if self._thread is not None:
            return
        if self.index.get_meta("feed") != _feed.FEED_VERSION:
            self.index.reset()
            self.index.set_meta("feed", _feed.FEED_VERSION)
        self._thread = threading.Thread(target=self._run, name="claimstore-recall", daemon=True)
        self._thread.start()
        self.poke()

    def poke(self) -> None:
        self._last_use = time.monotonic()
        self._wake.set()

    def stop(self, timeout: float = 2.0) -> None:
        self._stop.set()
        self._wake.set()
        if self._thread is not None:
            self._thread.join(timeout)
        closer = getattr(self.index.embedder, "close", None)
        if closer is not None:
            closer()
        try:
            self.index.close()
        except Exception:  # noqa: BLE001
            pass

    def _run(self) -> None:
        while not self._stop.is_set():
            self._wake.wait(timeout=60.0)
            self._wake.clear()
            if self._stop.is_set():
                return
            try:
                self.step()
            except Exception:  # noqa: BLE001 — the worker outlives any one bad pass
                logger.warning("recall: a feed pass failed", exc_info=True)

    def step(self) -> Dict[str, Any]:
        """One worker pass; public so tests can drive it without the thread."""
        if not self._enabled():
            return self._switched_off()
        self.index.settle()             # a purge a reader kept from finishing
        # Feed first: the index must never wait on a model download.
        stats = self.feed.catch_up(self._records(), deadline=time.monotonic() + SLICE_S)
        if self._meetings is not None:
            stats.update(_meetings.catch_up(self.index, self._meetings,
                                            deadline=time.monotonic() + SLICE_S))
        self._maybe_load()
        if self.index.embedder is not None:
            stats["embedded"] = self.index.embed_missing(EMBED_BATCH)
        more = (stats.get("deferred") or stats.get("meetings_deferred")
                or stats.get("embedded") == EMBED_BATCH)
        self._maybe_unload()
        self.last_stats = stats
        if more:
            # Backfill continues at once, but yields the CPU between batches.
            self._stop.wait(0.2)
            self._wake.set()
        return stats

    def _switched_off(self) -> Dict[str, Any]:
        """Off means the cache goes too. An index left behind would keep
        words the person deletes or marks while recall is off — nothing
        would apply those to it — so it is emptied, off the disk, and
        rebuilt from the ledger when recall is turned back on."""
        emb, self.index.embedder = self.index.embedder, None
        closer = getattr(emb, "close", None)
        if closer is not None:
            closer()
        self._embed_state = "none"
        if self.index.count():
            self.index.reset()
            self.index.purge()
        return {"skipped": "off"}

    def _maybe_load(self) -> None:
        emb = self.index.embedder
        alive = getattr(emb, "alive", None)
        if emb is not None and alive is not None and not alive():
            # Its process ended (a crash, the system reclaiming memory, a
            # wedge we killed). Searches meanwhile run on the keyword arms;
            # a new one is started a minute from now.
            self.index.embedder = None
            emb.close()
            self._embed_state = "failed:the embedder process ended"
            self._failed_at = time.monotonic() - RETRY_LOAD_S + 60.0
            logger.warning("recall: the embedder process ended; restarting it in a minute")
            return
        if self._load_embedder is None or emb is not None:
            return
        if self._embed_state.startswith("failed") and \
                time.monotonic() - self._failed_at < RETRY_LOAD_S:
            return
        if time.monotonic() - self._last_use > IDLE_UNLOAD_S:
            return          # nobody is here; a model loaded now would only be unloaded
        if self._loader is not None and self._loader.is_alive():
            return
        # Its own thread: a first-use download takes minutes, and the feed
        # must keep indexing new turns (keyword arms) meanwhile.
        self._embed_state = "loading"
        self._loader = threading.Thread(target=self._load, name="claimstore-recall-load",
                                        daemon=True)
        self._loader.start()

    def _load(self) -> None:
        try:
            emb, why = self._load_embedder()
        except Exception as e:  # noqa: BLE001
            emb, why = None, "%s: %s" % (type(e).__name__, e)
        if emb is None:
            self._embed_state = "failed:" + why
            self._failed_at = time.monotonic()
            logger.info("recall: keyword search only (%s)", why)
            return
        if self._stop.is_set():
            # Stopped while this was starting: nobody will unload it.
            closer = getattr(emb, "close", None)
            if closer is not None:
                closer()
            return
        self.index.embedder = emb
        self._embed_state = "loaded"
        self._wake.set()            # vectors for what was indexed meanwhile

    def _maybe_unload(self) -> None:
        if self.index.embedder is None:
            return
        if time.monotonic() - self._last_use > IDLE_UNLOAD_S:
            emb, self.index.embedder = self.index.embedder, None
            self.index._matrix = None
            closer = getattr(emb, "close", None)
            if closer is not None:
                closer()            # the child process ends: its memory goes back
            self._embed_state = "none"
            logger.info("recall: embedder unloaded after %ds idle", IDLE_UNLOAD_S)

    # ---------------------------------------------------------------- ask --

    def search(self, query: str, *, now: Optional[float] = None, exclude_thread: str = "",
               limit: int = SEARCH_LIMIT, kinds: Optional[Sequence[str]] = None) -> List[_index.Hit]:
        if not self._enabled() or not (query or "").strip():
            return []
        self.poke()
        try:
            hits = self.index.search(query, now=now, limit=limit * 2, per_thread=PER_THREAD,
                                     kinds=kinds)
        except Exception:  # noqa: BLE001
            logger.warning("recall: search failed", exc_info=True)
            return []
        if exclude_thread:
            # Case-blind: a mirrored session names its thread lower-cased.
            gone = exclude_thread.lower()
            hits = [h for h in hits if h.thread.lower() != gone]
        return hits[:limit]

    def block(self, query: str, *, now: Optional[float] = None, exclude_thread: str = "",
              budget_tokens: int = BLOCK_TOKENS) -> str:
        now = time.time() if now is None else now
        # Read before every reply and paid for on every turn: nothing to look
        # for, nothing fetched (text.worth_searching).
        if not _text.worth_searching(query):
            return ""
        # Conversations and meetings only: the facts are already in the prompt,
        # through the memory digest and the claims prefetch above this block. And only
        # rounds in which the person said something of their own: a "Yeah"
        # round matches every question a little, and answers none.
        hits = [h for h in self.search(query, now=now, exclude_thread=exclude_thread,
                                       kinds=("chunk", _meetings.KIND))
                if _text.worth_searching(_text.persons_part(h.text))]
        # A floor on the additive score: nothing is shown because it was the
        # least bad of a bad set (BLOCK_FLOOR). The tool, asked on purpose,
        # has none.
        hits = [h for h in hits if not h.scored or h.score >= BLOCK_FLOOR]
        packed = _index.pack(hits, budget_tokens, now=now, header=False)
        if not packed:
            return ""
        return ("FROM EARLIER CONVERSATIONS (dated; most recent is current; use only "
                "if relevant):\n" + packed)

    def status(self) -> Dict[str, Any]:
        return {"units": self.index.count(), "embedder": self._embed_state,
                "model": getattr(self.index.embedder, "model_id", ""), "last": self.last_stats}
