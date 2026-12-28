"""Where claimstore meets recall (docs/RECALL.md, slice A2).

Kept out of ``recall/`` so the library stays free of Hermes and of the
provider: this file knows where the index lives, which keys open a thread,
how a Hermes session maps to a ledger thread, and what the tool says.

Every entry point here is total: a failure is logged and costs recall, never
a turn.
"""

from __future__ import annotations

import json
import logging
import os
import sys
import threading
import time
from pathlib import Path
from typing import Any, Dict, Optional

logger = logging.getLogger(__name__)

#: Which embedder recall uses, by ``recall.embed.SPECS`` name. Chosen by the
#: bake-off in docs/RECALL.md; ``memory.claimstore.recall_embedder`` overrides
#: (``none`` for keyword search only).
DEFAULT_EMBEDDER = "e5-small"
#: Below this much memory the embedder is not started unless asked for by
#: name: loaded it is ~800 MB resident in its own process (measured), which
#: an 8 GB Mac running Memoe, Hermes and a browser should not have to find.
#: Recall works there on its keyword arms.
EMBED_MIN_RAM_GB = 15.0

SCHEMA = {
    "name": "moe_recall",
    "description": (
        "Search everything the person and you have said in earlier conversations, "
        "on this device and their other one (Mac and Away: Telegram, WhatsApp, texts), "
        "and, on the Mac, the notes and transcripts of meetings you sat in on. "
        "Use it when they refer to something from before that is not in this "
        "conversation or in memory — a name, a plan, a number, what they decided, "
        "when something happened. Returns dated passages, newest last; when they "
        "disagree, the most recent is current."),
    "parameters": {
        "type": "object",
        "properties": {
            "query": {"type": "string",
                      "description": "What to look for, in the person's words: names, "
                                     "places, things, not a question."},
        },
        "required": ["query"],
    },
}


def _section() -> Dict[str, Any]:
    from . import _config
    try:
        return _config() or {}
    except Exception:  # noqa: BLE001
        return {}


def enabled() -> bool:
    """Recall runs unless ``memory.claimstore.recall`` is false or Background
    thinking is off. Off means off (docs/RECALL.md, decision 8): nothing is
    indexed, fetched or searched, and the index is emptied. An unreadable
    switch is not "off", as in learn_turn.

    Off by default away from the Mac, until ``recall: true`` turns it on: a
    chat marked "Don't remember" before ``chat.memory`` existed carries no
    mark in the ledger until the person's Mac runs a build that writes one
    (``carryRememberMarks``), and a cloud computer indexing ahead of that
    would index the chat."""
    switch = _section().get("recall")
    if switch is False or (switch is None and sys.platform != "darwin"):
        return False
    try:
        from . import _sweep_module
        sweep = _sweep_module()
        if sweep is not None and sweep._deliver.read_config().get("backgroundThinking", True) is False:
            return False
    except Exception:  # noqa: BLE001
        pass
    return True


def recall_home(provider: Any) -> Optional[Path]:
    """``<ledger dir>/../recall`` — ``~/.moe/recall`` on a Mac, beside the
    ledger on Away. A cache: deleting it costs a rebuild, nothing else."""
    ledger = getattr(provider, "_ledger_dir", None)
    if ledger is None:
        return None
    return Path(ledger).expanduser().parent / "recall"


def _embedder_loader(home: Path):
    """What the worker calls to get an embedder: fetch it the first time
    (recall/fetch.py, pinned and checked), then load it. ``none`` as the
    configured name keeps recall on its keyword arms."""
    from .recall import embed as _embed
    from .recall import fetch as _fetch

    chosen = _section().get("recall_embedder")
    name = str(chosen or DEFAULT_EMBEDDER)
    if name == "none":
        return None
    if not chosen and _embed.physical_memory_gb() < EMBED_MIN_RAM_GB:
        logger.info("recall: keyword search only on a Mac with %.0f GB of memory",
                    _embed.physical_memory_gb())
        return None

    def load():
        ok, why = _fetch.ensure(home, name)
        if not ok:
            return None, why
        return _embed.load_remote(home / "models" / name, name, runtime=str(home / "runtime"))

    return load


_services: Dict[str, Any] = {}       # index path → [service, users]
_services_lock = threading.Lock()


def open_service(provider: Any, *, feed: bool):
    """One service per index file per process, shared by every session in it
    (a gateway runs a provider per session: one worker, one connection, one
    model in memory, not one each). ``close`` releases it."""
    home = recall_home(provider)
    if home is None:
        return None
    if not enabled():
        _remove_index(home)
        return None
    key = str(home / "index.sqlite")
    with _services_lock:
        entry = _services.get(key)
        if entry is None:
            svc = _new_service(provider, home)
            if svc is None:
                return None
            entry = _services[key] = [svc, 0]
        entry[1] += 1
        if feed:
            entry[0].start()
        return entry[0]


def _remove_index(home: Path) -> None:
    """Recall is off: the cache of the person's words goes. Rebuilt from the
    ledger if it is turned back on; nothing is lost but the time to build."""
    with _services_lock:
        if str(home / "index.sqlite") in _services:
            return              # open in this process; its service empties it
    for suffix in ("", "-wal", "-shm"):
        try:
            (home / ("index.sqlite" + suffix)).unlink()
        except FileNotFoundError:
            pass
        except OSError:
            logger.debug("recall: could not remove the index", exc_info=True)


def _new_service(provider: Any, home: Path):
    """The recall service for this provider, started when ``feed`` (only a
    primary session feeds the index; helpers and crons only search it).
    None when recall is off or cannot open."""
    store = getattr(provider, "_store", None)
    keyring = getattr(provider, "_keyring", None)
    if store is None:
        return None
    try:
        from ._sibling import moeledger
        lib = moeledger()
        if lib is None:
            return None
        threadcrypto = lib.threadcrypto
        from .recall import service as _service

        def key_for(thread: str):
            """Every key that may open the thread (§15.1), not only the
            sealing one: a thread adopted from another Mac reads under both."""
            if keyring is None:
                return []
            try:
                opening = getattr(keyring, "opening_keys", None)
                return list(opening(thread)) if opening else [keyring.key(thread)]
            except Exception:  # noqa: BLE001
                return []

        def records():
            store.refresh()
            return store.records()

        svc = _service.Service(
            home / "index.sqlite", records=records, key_for=key_for,
            read_turn=threadcrypto.read_turn, load_embedder=_embedder_loader(home),
            enabled=enabled, clean_user=type(provider)._persons_words,
            claims=lambda: _live_claims(store, getattr(provider, "_targets", []) or []),
            meetings=home.parent / "meetings")
        _exclude_from_backup(home)
        return svc
    except Exception:  # noqa: BLE001
        logger.warning("recall: could not open the index; recall is off for this session",
                       exc_info=True)
        return None


def _live_claims(store: Any, targets) -> list:
    """Every live claim as ``(id, text, when asserted)``."""
    at_of = {}
    for r in store.records():
        if r.get("kind") == "claim":
            from .recall.feed import epoch
            at_of[r.get("id")] = epoch(r.get("at"))
    out = []
    for target in targets:
        try:
            for c in store.resolve(target).live:
                out.append((c.id, c.text, at_of.get(c.record_id) or time.time()))
        except Exception:  # noqa: BLE001
            continue
    return out


def close(svc: Any) -> None:
    with _services_lock:
        for key, entry in list(_services.items()):
            if entry[0] is svc:
                entry[1] -= 1
                if entry[1] > 0:
                    return
                del _services[key]
                break
    try:
        svc.stop()
    except Exception:  # noqa: BLE001
        logger.debug("recall: stop failed", exc_info=True)


def _exclude_from_backup(home: Path) -> None:
    """The index is a cache of words the ledger keeps sealed; a backup of it
    would keep them readable after the person deleted them. Time Machine
    skips anything carrying this attribute (what ``tmutil addexclusion``
    writes, without its wait for a permission check — measured at ~10 s).
    Mac only, once, off the thread that opens the session."""
    if sys.platform != "darwin" or (home / ".backup-excluded").exists():
        return

    def mark():
        try:
            import subprocess
            home.mkdir(parents=True, exist_ok=True)
            subprocess.run(["/usr/bin/xattr", "-w", "com.apple.metadata:com_apple_backup_excludeItem",
                            "com.apple.backupd", str(home)],
                           capture_output=True, timeout=10, check=True)
            (home / ".backup-excluded").write_text("1", encoding="utf-8")
        except Exception:  # noqa: BLE001
            logger.debug("recall: could not exclude the index from backups", exc_info=True)

    threading.Thread(target=mark, name="claimstore-recall-backup", daemon=True).start()


# ------------------------------------------------------- the conversation --

_session_threads: Dict[str, Any] = {}      # session → (thread, when looked up)
_session_lock = threading.Lock()


def current_thread(provider: Any, session_id: str) -> str:
    """The ledger thread this Hermes session is — so recall does not hand the
    model the conversation it is already in. A mirrored session names it
    (``ledger-<thread>``); a Mac session is looked up in the app's
    ``brain-sessions.json`` (the turn records it has seen) and the thread
    they belong to. "" when it cannot be told."""
    sid = str(session_id or "")
    if not sid:
        return ""
    if sid.lower().startswith("ledger-"):
        return sid[len("ledger-"):]
    with _session_lock:
        found = _session_threads.get(sid)
        if found is not None and (found[0] or time.monotonic() - found[1] < 60.0):
            return found[0]
    thread = ""
    try:
        path = Path(provider._ledger_dir) / "brain-sessions.json"
        seen = (json.loads(path.read_text(encoding="utf-8")).get("sessions") or {}).get(sid)
        ids = set(seen if isinstance(seen, list) else (seen or {}))
        if ids:
            for r in provider._store.records():
                if r.get("id") in ids and r.get("kind") == "turn":
                    body = r.get("body") or {}
                    thread = body.get("thread") or ""
                    if thread:
                        break
    except Exception:  # noqa: BLE001
        thread = ""
    with _session_lock:
        # A miss is remembered for a minute: the session's first turns reach
        # the ledger shortly after it starts, and a miss must not cost a scan
        # of every record on every turn until then.
        _session_threads[sid] = (thread, time.monotonic())
    return thread


def prefetch_block(provider: Any, query: str, session_id: str) -> str:
    svc = getattr(provider, "_recall", None)
    if svc is None:
        return ""
    try:
        from .learn_turn import no_memory
        if no_memory():
            # A chat that is not remembered does not reach into memory either:
            # the person asked for it to stand apart.
            return ""
        return svc.block(query, exclude_thread=current_thread(provider, session_id))
    except Exception:  # noqa: BLE001
        logger.debug("recall: prefetch failed", exc_info=True)
        return ""


def handle(provider: Any, args: Dict[str, Any]) -> Dict[str, Any]:
    svc = getattr(provider, "_recall", None)
    if svc is None:
        return {"error": "off", "detail": "recall is off on this device"}
    from .learn_turn import NOT_REMEMBERED, no_memory
    if no_memory():
        return {"error": "refused", "detail": NOT_REMEMBERED + "; it does not reach into memory either"}
    query = str(args.get("query") or "").strip()
    if not query:
        return {"error": "bad_args", "detail": "query is required"}
    from .recall import index as _index
    from .recall import service as _service
    from .recall import text as _text
    now = time.time()
    hits = svc.search(query, now=now, limit=_service.TOOL_LIMIT,
                      exclude_thread=current_thread(provider, getattr(provider, "_session_id", "")))
    # The best that fit the budget, replies past the first few cut, then
    # shown in the order they were said.
    shown = _index.select(hits, _service.TOOL_TOKENS)
    shown.sort(key=lambda h: h.at)
    return {
        "today": _index.stamp(now),
        "passages": [dict({"date": "%s, %s" % (_index.stamp(h.at), _text.ago(h.at, now)),
                           "text": h.text},
                          **({"conversation": "ledger-" + h.thread} if h.kind == "chunk" else
                             {"meeting": h.thread.split(":", 1)[1]} if h.kind == "meeting" else
                             {"kind": "remembered fact"}))
                     for h in shown],
        "note": ("" if shown else "nothing found; try other words — names, places, things"),
    }
