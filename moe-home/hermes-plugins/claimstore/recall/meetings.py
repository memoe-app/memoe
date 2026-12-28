"""Meetings as a source of recall (docs/RECALL.md, slice S). Mac only.

A meeting lives in ``<Moe home>/meetings/<folder>/`` (MEETING-MODE.md):
``meeting.json`` (``startedAt``, ``eventTitle``), ``summary.md`` (a title
line, a date line, the notes), and the transcript — ``transcript-clean.txt``
when the app has tidied it, ``transcript.txt`` otherwise, both in
``[mm:ss] who: words`` lines. None of it is on the ledger and none of it
leaves the Mac, so it is indexed here, from the folder, on the device that
has it.

Units: the summary in one or more ``meeting`` units, and the transcript in
windows of about CHUNK_CHARS, each opening with the meeting's title and date
so a window found alone still says which meeting it is from, and dated at
the moment in the call it starts. Thread ``meeting:<folder>``. A folder is
read again when one of its files changes (the fingerprint is kept in the
index's ``fed`` table, so an index rebuild reads every meeting again), and
a folder that is gone takes its units with it, off the disk.

Only what the person let reach their AI. A meeting recorded with
Settings › Meetings › "Summarise with your AI" off is promised that nothing
about it leaves the Mac, and a recalled passage goes into the prompt — so a
meeting is indexed only when its record says it was ``summarised`` and is not
``incomplete`` (the rule of the other meeting reader, lib/moe_items.py), and
only while that setting is on in ``config.json``. Turned off, every meeting
leaves the index, off the disk; a config that cannot be read counts as off.

Paused spans ("off the record") were never transcribed, so there is nothing
of them to leave out.
"""

from __future__ import annotations

import calendar
import hashlib
import json
import logging
import re
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from . import index as _index

logger = logging.getLogger(__name__)

THREAD_PREFIX = "meeting:"
KIND = "meeting"
CHUNK_CHARS = 1600
#: Folders read per pass: a first index of a long history is spread over
#: several passes, as the feed's backfill is.
PER_PASS = 8
_LINE = re.compile(r"^\[(\d+):(\d\d)(?::(\d\d))?\]\s*(.*)$")
_FILES = ("meeting.json", "summary.md", "transcript-clean.txt", "transcript.txt")


def _started(folder: Path, meta: Dict[str, Any]) -> float:
    at = meta.get("startedAt")
    if isinstance(at, str):
        try:
            return float(calendar.timegm(time.strptime(at[:19], "%Y-%m-%dT%H:%M:%S")))
        except ValueError:
            pass
    m = re.match(r"(\d{4})-(\d\d)-(\d\d)-(\d\d)(\d\d)", folder.name)
    if m:
        return time.mktime(tuple(int(x) for x in m.groups()) + (0, 0, 0, -1))
    try:
        return folder.stat().st_mtime
    except OSError:
        return time.time()


def summarising(home: Optional[Path]) -> bool:
    """Settings › Meetings › "Summarise with your AI" (``meetingSummarise``,
    default on, as Config.swift decodes it). Unreadable is off."""
    if home is None:
        return False
    try:
        cfg = json.loads((home / "config.json").read_text(encoding="utf-8"))
    except FileNotFoundError:
        return True                     # a fresh home: the app's default
    except (OSError, ValueError):
        return False
    if not isinstance(cfg, dict):
        return False
    return cfg.get("meetingSummarise", True) is not False


def allowed(meta: Dict[str, Any]) -> bool:
    """This meeting went to the person's AI already, and is finished."""
    return bool(meta.get("summarised")) and not meta.get("incomplete")


def fingerprint(folder: Path) -> str:
    parts = []
    for name in _FILES:
        try:
            st = (folder / name).stat()
            parts.append("%s:%d:%d" % (name, st.st_size, int(st.st_mtime)))
        except OSError:
            continue
    return hashlib.sha1("|".join(parts).encode("utf-8")).hexdigest()[:16]


def _title(folder: Path, meta: Dict[str, Any], summary: str) -> str:
    for line in summary.splitlines():
        if line.startswith("# "):
            return line[2:].strip()
    t = meta.get("eventTitle")
    return t.strip() if isinstance(t, str) and t.strip() else "a meeting"


def units_for(folder: Path) -> List[_index.Unit]:
    """Every unit of one meeting folder; [] when it holds nothing to read."""
    try:
        meta = json.loads((folder / "meeting.json").read_text(encoding="utf-8"))
        if not isinstance(meta, dict):
            meta = {}
    except (OSError, ValueError):
        meta = {}
    if not allowed(meta):
        return []
    summary = _read(folder / "summary.md")
    transcript = _read(folder / "transcript-clean.txt") or _read(folder / "transcript.txt")
    if not summary.strip() and not transcript.strip():
        return []
    start = _started(folder, meta)
    title = _title(folder, meta, summary)
    # Local, as the meeting's own date line is: an 8 pm call is that evening's.
    head = "Meeting \u201c%s\u201d, %s" % (title, time.strftime("%Y-%m-%d (%a) %H:%M", time.localtime(start)))
    thread = THREAD_PREFIX + folder.name
    out: List[_index.Unit] = []
    body = "\n".join(l for l in summary.splitlines()
                     if not l.startswith("# ") and not re.match(r"^_.*_$", l.strip())).strip()
    for n, piece in enumerate(_windows(body.splitlines(), CHUNK_CHARS)):
        words = "%s, notes:\n%s" % (head, piece[1])
        out.append(_index.Unit(id=_uid(folder.name, "s%d" % n, words), kind=KIND,
                               text=words, at=start,
                               thread=thread, sources=[folder.name], origin="meeting"))
    lines = [l for l in transcript.splitlines() if l.strip()]
    for n, (offset, piece) in enumerate(_windows(lines, CHUNK_CHARS)):
        words = "%s, at %s:\n%s" % (head, _clock(offset), piece)
        out.append(_index.Unit(id=_uid(folder.name, "t%d" % n, words), kind=KIND,
                               text=words,
                               at=start + offset, thread=thread, sources=[folder.name],
                               origin="meeting"))
    return out


def _uid(folder: str, part: str, words: str) -> str:
    """Named by what it says, so rewritten notes are new units and the old
    words leave; unchanged ones keep their vectors."""
    return "m:%s:%s:%s" % (folder, part, hashlib.sha1(words.encode("utf-8")).hexdigest()[:10])


def _read(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


def _offset(line: str) -> Optional[float]:
    m = _LINE.match(line)
    if not m:
        return None
    a, b, c = m.group(1), m.group(2), m.group(3)
    return float(int(a) * 3600 + int(b) * 60 + int(c)) if c else float(int(a) * 60 + int(b))


def _clock(seconds: float) -> str:
    s = int(seconds)
    return "%d:%02d:%02d" % (s // 3600, s % 3600 // 60, s % 60) if s >= 3600 else "%d:%02d" % (s // 60, s % 60)


def _windows(lines: List[str], limit: int) -> List[Tuple[float, str]]:
    """Consecutive lines in pieces of about ``limit`` characters, each with
    the call offset of its first line (0 when the lines carry none). A line
    longer than ``limit`` is a piece of its own, cut."""
    out: List[Tuple[float, str]] = []
    cur: List[str] = []
    size = 0
    first: Optional[float] = None
    for line in lines:
        if cur and size + len(line) + 1 > limit:
            out.append((first or 0.0, "\n".join(cur)))
            cur, size, first = [], 0, None
        if first is None:
            first = _offset(line)
        while len(line) > limit:        # a long monologue: pieces of its own
            out.append((first or 0.0, "\n".join(cur + [line[:limit]])))
            cur, size, line = [], 0, line[limit:]
        cur.append(line)
        size += len(line) + 1
    if cur:
        out.append((first or 0.0, "\n".join(cur)))
    return out


def catch_up(ix: "_index.Index", root: Optional[Path], *, deadline: Optional[float] = None,
             per_pass: int = PER_PASS) -> Dict[str, int]:
    """Bring the index level with the meetings folder. Never raises."""
    stats = {"meetings": 0, "meeting_units": 0, "meetings_gone": 0, "meetings_deferred": 0}
    on = summarising(root.parent if root else None)
    try:
        folders = sorted(p for p in root.iterdir() if p.is_dir()) if on and root and root.is_dir() else []
    except OSError:
        folders = []
    present = {p.name for p in folders}
    # Gone from the disk, or the setting turned off: gone from recall, words
    # and all, with the marks that would keep a restored folder out.
    known = {t[len(THREAD_PREFIX):] for t in ix.threads(THREAD_PREFIX)}
    for name in sorted(known - present):
        stats["meetings_gone"] += 1 if ix.forget_thread(THREAD_PREFIX + name) else 0
        ix.unmark_fed("meeting:%s@" % name)
    if not on:
        ix.unmark_fed("meeting:")
    fed = ix.fed_ids()
    done = 0
    for folder in reversed(folders):                 # the newest first
        mark = "meeting:%s@%s" % (folder.name, fingerprint(folder))
        if mark in fed:
            continue
        if done >= per_pass or (deadline is not None and time.monotonic() > deadline):
            stats["meetings_deferred"] += 1
            continue
        try:
            units = units_for(folder)
            added, removed = ix.replace_thread(THREAD_PREFIX + folder.name, units)
        except Exception:  # noqa: BLE001 — one bad folder never stops the rest
            logger.warning("recall: could not index the meeting %s", folder.name, exc_info=True)
            continue
        # A rewrite is not a deletion: the old words go at the next merge,
        # and a deleted meeting is purged above. One mark per folder.
        ix.unmark_fed("meeting:%s@" % folder.name)
        ix.mark_fed([mark])
        stats["meetings"] += 1 if units else 0
        stats["meeting_units"] += added
        done += 1
    return stats
