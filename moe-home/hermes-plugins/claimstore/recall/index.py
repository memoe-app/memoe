"""The recall index: one SQLite file, rebuildable, never the source of truth.

docs/RECALL.md. Every row here can be recomputed from the ledger, so the file
may be deleted at any time. A *unit* is one recallable passage: a piece of a
conversation round (``chunk``), and from later slices an extracted fact or an
observation. Each unit names the ledger thread and records it came from, so a
``thread.delete`` can take every derived unit with it.

Search runs up to three arms with no model call — vectors (when an embedder is
loaded), whole-word BM25, and trigram BM25 for Hebrew — and fuses them by
reciprocal rank (k=60, Hindsight's constant), then applies a small recency
boost. Packing turns the best hits into a block the model reads, dated, in the
order they were said.
"""

from __future__ import annotations

import json
import logging
import math
import os
import sqlite3
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Sequence, Set, Tuple

from . import text as _text

logger = logging.getLogger(__name__)

SCHEMA_VERSION = 1

SCHEMA = """
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE IF NOT EXISTS units (
  rowid INTEGER PRIMARY KEY AUTOINCREMENT,  -- never reused: a vector names its unit by rowid
  id TEXT UNIQUE NOT NULL,          -- stable: source record id + part
  kind TEXT NOT NULL,               -- chunk | fact | obs
  thread TEXT NOT NULL DEFAULT '',  -- ledger thread ('' when none)
  sources TEXT NOT NULL DEFAULT '[]', -- JSON list of ledger record ids
  at REAL NOT NULL,                 -- when it was said (epoch seconds)
  text TEXT NOT NULL,
  origin TEXT NOT NULL DEFAULT '',  -- mac | away | eval | …
  expired_at REAL,                  -- set when a later unit supersedes it
  proof INTEGER NOT NULL DEFAULT 1
);
CREATE INDEX IF NOT EXISTS units_thread ON units(thread);
CREATE INDEX IF NOT EXISTS units_at ON units(at);
CREATE VIRTUAL TABLE IF NOT EXISTS units_fts USING fts5(
  text, content='units', content_rowid='rowid', tokenize='unicode61 remove_diacritics 2');
CREATE VIRTUAL TABLE IF NOT EXISTS units_tri USING fts5(
  text, content='units', content_rowid='rowid', tokenize='trigram');
CREATE TRIGGER IF NOT EXISTS units_ai AFTER INSERT ON units BEGIN
  INSERT INTO units_fts(rowid, text) VALUES (new.rowid, new.text);
  INSERT INTO units_tri(rowid, text) VALUES (new.rowid, new.text);
END;
CREATE TRIGGER IF NOT EXISTS units_ad AFTER DELETE ON units BEGIN
  INSERT INTO units_fts(units_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
  INSERT INTO units_tri(units_tri, rowid, text) VALUES ('delete', old.rowid, old.text);
  DELETE FROM vecs WHERE rowid = old.rowid;
END;
CREATE TABLE IF NOT EXISTS fed (id TEXT PRIMARY KEY) WITHOUT ROWID;  -- ledger records seen
CREATE TABLE IF NOT EXISTS vecs (
  rowid INTEGER PRIMARY KEY,        -- units.rowid
  model TEXT NOT NULL,
  q BLOB NOT NULL                   -- int8, unit vector × 127
);
"""

#: Reciprocal rank fusion constant (Hindsight's k; Graphiti's k=1 piles weight
#: onto the top rank of whichever arm happens to be loudest).
RRF_K = 60
#: Candidates each arm contributes before fusion.
ARM_DEPTH = 50
#: Recency: linear over a year, floor 0.1, worth ±10% (Hindsight's α=0.2).
RECENCY_DAYS = 365.0
RECENCY_ALPHA = 0.2
#: A unit said inside the window a question names ("last month", "in
#: October", text.when) has its fused score multiplied by 1 + this, and the
#: window's own units join the candidates as a fourth arm. Off: measured on
#: LongMemEval-S it cost coverage on all 500 (0.957 → 0.943 at 1.0, 0.946 at
#: 0.3), and in answers it gained 2 of 66 time questions and 0 of the 56 that
#: name a window — noise. Kept as a knob, as PER_THREAD is, because the
#: benchmark's session dates are not when things happened and a person's
#: ledger's are; worth measuring on real questions before turning on.
WHEN_BOOST = 0.0
#: How the arms are combined. "rrf": reciprocal rank fusion, which keeps only
#: each arm's order — the least bad of a bad set ranks as well as a true
#: match. "additive": mem0's hybrid scoring (mem0/utils/scoring.py,
#: Apache-2.0): a keyword score squashed to 0–1 by a sigmoid whose midpoint
#: rises with the query's length, added to a semantic score, and a floor on
#: the semantic score before adding. One change: mem0's semantic score is a
#: raw cosine with a 0.1 floor tuned for OpenAI's embeddings, and e5 puts
#: every cosine between 0.84 and 0.88. Here the semantic score is how far a
#: unit stands out from the person's *whole* memory for this query — its
#: z-score against every stored vector, which the flat scan computes anyway
#: — through a sigmoid. Keyword-only (no embedder) stays on RRF.
FUSION = "additive"
#: z of a unit's cosine at which the semantic score is 0.5, and the slope.
Z_MID = 2.0
Z_STEEP = 1.5
#: A candidate whose semantic score is below this and whose keyword score is
#: below KW_RESCUE is dropped (mem0 drops on the semantic floor alone; a bare
#: name, "Okafor", matches by its letters long before its meaning).
SEM_FLOOR = 0.2
KW_RESCUE = 0.6
#: The keyword arm's best few are never dropped by the floor: the only
#: passage with "Okafor" in it is a candidate whatever its meaning scored.
KW_KEEP = 3
#: Below this many stored vectors a z-score describes nothing (a new
#: person's memory, a test): rank fusion, unscored, and no floor.
MIN_POPULATION = 200
#: A rough token: four characters. Good enough to keep a block in budget.
CHARS_PER_TOKEN = 4


@dataclass
class Unit:
    id: str
    kind: str
    text: str
    at: float
    thread: str = ""
    sources: Sequence[str] = ()
    origin: str = ""


@dataclass
class Hit:
    id: str
    kind: str
    text: str
    at: float
    thread: str
    score: float
    arms: Dict[str, int] = field(default_factory=dict)   # arm → rank (1-based)
    #: True when ``score`` is the additive 0–1 score (FUSION), which a floor
    #: can be set on; False for an RRF score, which only orders.
    scored: bool = False


class Index(object):
    """One recall index file. Thread-safe, with two connections: writes go
    through one under ``_lock``, searches through the other under ``_rlock``.
    In WAL mode a reader never waits for a writer, so a search on the reply
    path waits neither for an embedding nor for another session's (or
    process's) write, merge or checkpoint. No model call is made under
    either lock."""

    def __init__(self, path, embedder=None) -> None:
        self.path = str(path)
        memory = self.path == ":memory:"
        if not memory:
            folder = Path(self.path).parent
            folder.mkdir(parents=True, exist_ok=True)
            try:
                folder.chmod(0o700)
            except OSError:
                pass
        # The file holds opened conversation text: its -wal and -shm are
        # created under this umask, so they are private like the file.
        old = os.umask(0o077)
        try:
            self._db = sqlite3.connect(self.path, check_same_thread=False, isolation_level=None,
                                       timeout=10.0)
            # A deleted unit's words are overwritten, not left in free pages:
            # deleting a conversation must take its words off the disk.
            self._db.execute("PRAGMA secure_delete=ON")
            self._db.execute("PRAGMA busy_timeout=10000")
            self._db.execute("PRAGMA journal_mode=MEMORY" if memory else "PRAGMA journal_mode=WAL")
            self._db.execute("PRAGMA synchronous=NORMAL")
            self._db.executescript(SCHEMA)
            self._db.execute("INSERT OR IGNORE INTO meta(key, value) VALUES ('schema', ?)",
                             (str(SCHEMA_VERSION),))
            if memory:
                self._rdb = self._db
            else:
                self._rdb = sqlite3.connect(self.path, check_same_thread=False,
                                            isolation_level=None, timeout=2.0)
                self._rdb.execute("PRAGMA busy_timeout=2000")
        finally:
            os.umask(old)
        if not memory:
            for suffix in ("", "-wal", "-shm"):
                try:
                    Path(self.path + suffix).chmod(0o600)
                except OSError:
                    pass
        self._lock = threading.RLock()
        # The reading side, and the matrix it searches. One lock when the
        # index is in memory, where there is only one connection.
        self._rlock = self._lock if memory else threading.RLock()
        self._purge_pending = False
        self.embedder = embedder
        self._matrix = None        # int8 (n, dim) for the embedder's model
        self._matrix_rows = None   # rowids, aligned
        self._matrix_model = ""
        self._dead = 0             # rows in the matrix whose unit is gone
        self._gen = None           # the file's write generation the matrix reflects

    # ------------------------------------------------------------ writing --

    def _embed(self, texts: Sequence[str]):
        """Vectors for ``texts``, or None when there is no embedder or it
        failed — a unit without a vector is still a unit, and
        ``embed_missing`` fills it in later."""
        emb = self.embedder
        if emb is None or not texts:
            return None, None
        try:
            return emb.embed_documents(list(texts)), emb.model_id
        except Exception as e:  # noqa: BLE001
            logger.warning("recall: embedding failed (%s: %s); stored without vectors",
                           type(e).__name__, e)
            return None, None

    def _insert(self, units: Sequence[Unit], vecs, model: Optional[str]) -> List[Tuple[int, int]]:
        """Inside a transaction: insert the units not present. Returns
        (rowid, position in ``units``) for each inserted."""
        out: List[Tuple[int, int]] = []
        for n, u in enumerate(units):
            cur = self._db.execute(
                "INSERT OR IGNORE INTO units(id, kind, thread, sources, at, text, origin) "
                "VALUES (?, ?, ?, ?, ?, ?, ?)",
                (u.id, u.kind, u.thread or "", json.dumps(list(u.sources)), float(u.at),
                 u.text, u.origin or ""))
            if cur.rowcount != 1:
                continue            # already there (another writer, or twice in one batch)
            out.append((cur.lastrowid, n))
            if vecs is not None and model:
                self._db.execute("INSERT OR REPLACE INTO vecs(rowid, model, q) VALUES (?, ?, ?)",
                                 (cur.lastrowid, model, _quantise(vecs[n])))
        return out

    def _bump(self) -> int:
        """Inside a write transaction: count it. Every connection, in every
        process, sees the count move — which ``PRAGMA data_version`` does not
        do for a connection's own commits — so the matrix knows whether what
        it holds is everything that was written."""
        self._db.execute("INSERT INTO meta(key, value) VALUES ('gen', '1') ON CONFLICT(key) "
                         "DO UPDATE SET value = CAST(value AS INTEGER) + 1")
        return int(self._db.execute("SELECT value FROM meta WHERE key = 'gen'").fetchone()[0])

    def _after_write(self, gen: int, rows: Sequence[int] = (), vecs=None,
                     model: Optional[str] = None, dead: int = 0) -> None:
        """Keep a loaded matrix current with what this connection just wrote,
        instead of reading every vector again on the next search — but only
        when nobody else wrote since it was read (``gen`` follows it by one);
        otherwise the next search reads it again."""
        with self._rlock:
            if self._matrix is None:
                return
            if self._gen != gen - 1:
                self._gen = None
                return
            self._dead += max(0, dead)
            if vecs is not None and len(rows) and model == self._matrix_model:
                import numpy as np
                add = np.stack([np.frombuffer(_quantise(v), dtype=np.int8) for v in vecs])
                if add.shape[1] == self._matrix.shape[1]:
                    self._matrix = np.concatenate([self._matrix, add])
                    self._matrix_rows = np.concatenate(
                        [self._matrix_rows, np.asarray(rows, dtype=np.int64)])
                else:
                    self._gen = None
                    return
            self._gen = gen

    def _read_gen(self) -> int:
        row = self._rdb.execute("SELECT value FROM meta WHERE key = 'gen'").fetchone()
        return int(row[0]) if row else 0

    def add(self, units: Sequence[Unit], vectors=None) -> int:
        """Insert units not already present (by id); embed them first when an
        embedder is set and ``vectors`` is not given. Returns how many were new."""
        if not units:
            return 0
        units = list({u.id: u for u in units}.values())
        with self._lock:
            have = self._existing([u.id for u in units])
        fresh = [u for u in units if u.id not in have]
        if not fresh:
            return 0
        if vectors is not None:
            by_id = {u.id: vectors[i] for i, u in enumerate(units)}
            vecs, model = [by_id[u.id] for u in fresh], getattr(self.embedder, "model_id", None)
        else:
            vecs, model = self._embed([u.text for u in fresh])
        with self._lock:
            self._db.execute("BEGIN IMMEDIATE")
            try:
                inserted = self._insert(fresh, vecs, model)
                gen = self._bump()
                self._db.execute("COMMIT")
            except Exception:
                self._db.execute("ROLLBACK")
                raise
        self._after_write(gen, [r for r, _ in inserted],
                          [vecs[n] for _, n in inserted] if vecs is not None else None, model)
        return len(inserted)

    def _existing(self, ids: Sequence[str]) -> Set[str]:
        have: Set[str] = set()
        for i in range(0, len(ids), 500):
            part = ids[i:i + 500]
            have |= {r[0] for r in self._db.execute(
                "SELECT id FROM units WHERE id IN (%s)" % ",".join("?" * len(part)), part)}
        return have

    def embed_missing(self, limit: int = 256) -> int:
        """Embed up to ``limit`` units that have no vector for the current
        embedder (a model switch, or units added while it was not loaded)."""
        emb = self.embedder
        if emb is None:
            return 0
        with self._lock:
            rows = self._db.execute(
                "SELECT u.rowid, u.text FROM units u LEFT JOIN vecs v ON v.rowid = u.rowid "
                "AND v.model = ? WHERE v.rowid IS NULL LIMIT ?",
                (emb.model_id, limit)).fetchall()
        if not rows:
            return 0
        vecs, model = self._embed([t for _, t in rows])
        if vecs is None:
            return 0
        with self._lock:
            self._db.execute("BEGIN IMMEDIATE")
            try:
                done = []
                for (rowid, _), v in zip(rows, vecs):
                    cur = self._db.execute(
                        "INSERT OR REPLACE INTO vecs(rowid, model, q) SELECT ?, ?, ? "
                        "WHERE EXISTS (SELECT 1 FROM units WHERE rowid = ?)",
                        (rowid, model, _quantise(v), rowid))
                    if cur.rowcount == 1:
                        done.append((rowid, v))
                gen = self._bump()
                self._db.execute("COMMIT")
            except Exception:
                self._db.execute("ROLLBACK")
                raise
        self._after_write(gen, [r for r, _ in done], [v for _, v in done] if done else None, model)
        return len(rows)

    def _delete_where(self, where: str, args: Sequence[Any]) -> int:
        return max(0, self._db.execute("DELETE FROM units WHERE " + where, args).rowcount)

    def forget_thread(self, thread: str) -> int:
        """Every unit derived from ``thread``, off the disk. Returns how many went."""
        if not thread:
            return 0
        with self._lock:
            self._db.execute("BEGIN IMMEDIATE")
            try:
                n = self._delete_where("thread = ?", (thread,))
                gen = self._bump()
                self._db.execute("COMMIT")
            except Exception:
                self._db.execute("ROLLBACK")
                raise
        self._after_write(gen, dead=n)
        if n:
            self.purge()
        return n

    def purge(self) -> None:
        """Make deleted words unrecoverable from the file. ``secure_delete``
        zeroes freed pages, but FTS5 records a deletion as a marker in a new
        segment and keeps the old segment, words and all, until a merge — so
        both keyword indexes are merged, then the journal is folded in and
        truncated. For a deletion the person asked for; routine updates
        don't need it."""
        with self._lock:
            for table in ("units_fts", "units_tri"):
                self._db.execute("INSERT INTO %s(%s) VALUES ('optimize')" % (table, table))
        self._purge_pending = True
        self.settle()

    def settle(self) -> bool:
        """Fold the journal into the file and truncate it, if a purge is
        still owed. A reader holding a snapshot makes the checkpoint report
        busy rather than fail (SQLite returns ``(1, …)`` and raises nothing),
        so the result is read and the purge stays owed until it goes
        through; the service calls this on every pass. True when settled."""
        if not self._purge_pending:
            return True
        if self.path == ":memory:":
            self._purge_pending = False
            return True
        with self._lock:
            try:
                busy = self._db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0]
            except sqlite3.OperationalError:
                busy = 1
        self._purge_pending = bool(busy)
        return not self._purge_pending

    def forget_sources(self, record_ids: Iterable[str]) -> int:
        ids = set(record_ids)
        if not ids:
            return 0
        with self._lock:
            self._db.execute("BEGIN IMMEDIATE")
            try:
                doomed = [r[0] for r in self._db.execute("SELECT rowid, sources FROM units")
                          if ids & set(json.loads(r[1] or "[]"))]
                for rowid in doomed:
                    self._delete_where("rowid = ?", (rowid,))
                gen = self._bump()
                self._db.execute("COMMIT")
            except Exception:
                self._db.execute("ROLLBACK")
                raise
        self._after_write(gen, dead=len(doomed))
        return len(doomed)

    def replace_thread(self, thread: str, units: Sequence[Unit]) -> Tuple[int, int]:
        """Make ``thread``'s units exactly ``units``, in one transaction: the
        new ones in, the ones no longer there out. Unchanged units keep their
        vectors; new ones are embedded before the lock is taken, and a failed
        embedding stores them without vectors rather than losing them.
        Returns (added, removed)."""
        units = list({u.id: u for u in units}.values())
        with self._lock:
            have = {r[0] for r in self._db.execute(
                "SELECT id FROM units WHERE thread = ?", (thread,))}
        fresh = [u for u in units if u.id not in have]
        vecs, model = self._embed([u.text for u in fresh])
        keep = {u.id for u in units}
        with self._lock:
            self._db.execute("BEGIN IMMEDIATE")
            try:
                now_have = {r[0] for r in self._db.execute(
                    "SELECT id FROM units WHERE thread = ?", (thread,))}
                removed = 0
                for uid in now_have - keep:
                    removed += self._delete_where("id = ?", (uid,))
                inserted = self._insert(fresh, vecs, model)
                gen = self._bump()
                self._db.execute("COMMIT")
            except Exception:
                self._db.execute("ROLLBACK")
                raise
        self._after_write(gen, [r for r, _ in inserted],
                          [vecs[n] for _, n in inserted] if vecs is not None else None, model,
                          dead=removed)
        return len(inserted), removed

    def reset(self) -> None:
        """Empty it: every unit, vector and fed mark. The ledger is the source."""
        with self._lock:
            self._db.execute("BEGIN IMMEDIATE")
            self._db.execute("DELETE FROM units")
            self._db.execute("DELETE FROM fed")
            self._db.execute("DELETE FROM vecs")
            self._bump()
            self._db.execute("COMMIT")
        with self._rlock:
            self._matrix = None

    def threads(self, prefix: str) -> Set[str]:
        """Every thread whose name starts with ``prefix``."""
        with self._lock:
            return {r[0] for r in self._db.execute(
                "SELECT DISTINCT thread FROM units WHERE substr(thread, 1, ?) = ?",
                (len(prefix), prefix))}

    def fed_ids(self) -> Set[str]:
        with self._lock:
            return {r[0] for r in self._db.execute("SELECT id FROM fed")}

    def mark_fed(self, ids: Iterable[str]) -> None:
        ids = list(ids)
        if not ids:
            return
        with self._lock:
            self._db.executemany("INSERT OR IGNORE INTO fed(id) VALUES (?)", [(i,) for i in ids])

    def unmark_fed(self, prefix: str) -> None:
        """Forget every fed mark starting with ``prefix``."""
        with self._lock:
            self._db.execute("DELETE FROM fed WHERE substr(id, 1, ?) = ?", (len(prefix), prefix))

    def count(self) -> int:
        with self._rlock:
            return self._rdb.execute("SELECT count(*) FROM units").fetchone()[0]

    def get_meta(self, key: str) -> Optional[str]:
        with self._lock:
            row = self._db.execute("SELECT value FROM meta WHERE key = ?", (key,)).fetchone()
        return row[0] if row else None

    def set_meta(self, key: str, value: str) -> None:
        with self._lock:
            self._db.execute("INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)", (key, value))

    def close(self) -> None:
        self.settle()
        with self._lock, self._rlock:
            if self._rdb is not self._db:
                self._rdb.close()
            self._db.close()

    # ------------------------------------------------------------- arms --

    def _load_matrix(self, model: str, dim: int):
        """The vectors for ``model``, read once and then kept current by this
        connection's own writes; read again when another connection wrote
        (the write generation moved) or when a fifth of the rows belong to deleted units."""
        import numpy as np
        gen = self._read_gen()
        fresh = (self._matrix is not None and self._matrix_model == model
                 and self._gen == gen
                 and self._dead <= max(500, len(self._matrix_rows) // 5))
        if fresh:
            return self._matrix, self._matrix_rows
        rows = self._rdb.execute(
            "SELECT v.rowid, v.q FROM vecs v JOIN units u ON u.rowid = v.rowid "
            "WHERE v.model = ? AND u.expired_at IS NULL", (model,)).fetchall()
        if not rows:
            self._matrix = np.zeros((0, dim), dtype=np.int8)
            self._matrix_rows = np.zeros((0,), dtype=np.int64)
        else:
            self._matrix_rows = np.array([r[0] for r in rows], dtype=np.int64)
            self._matrix = np.frombuffer(b"".join(r[1] for r in rows), dtype=np.int8).reshape(
                len(rows), -1).copy()
        self._matrix_model = model
        self._gen = gen
        self._dead = 0
        return self._matrix, self._matrix_rows

    def _semantic(self, query: str, depth: int) -> List[Tuple[int, float]]:
        return self._semantic_scan(query, depth)[0]

    def _semantic_scan(self, query: str, depth: int):
        """(top hits, every row's z-score by rowid). The second is empty
        when there is no embedder or no vectors."""
        emb = self.embedder
        if emb is None:
            return [], {}
        import numpy as np
        q = np.asarray(emb.embed_query(query), dtype=np.float32)      # outside the locks
        with self._rlock:
            matrix, rows = self._load_matrix(emb.model_id, emb.dim)
            dead = self._dead
        if matrix.shape[0] == 0 or matrix.shape[1] != q.shape[0]:
            return [], {}
        # Rows of deleted units are still in the matrix until the next reload;
        # ask for more so they cannot crowd the live ones out.
        want = min(len(rows), depth + dead)
        scores = matrix.astype(np.float32) @ q / 127.0
        top = np.argpartition(-scores, want - 1)[:want] if want < len(scores) else np.arange(len(scores))
        top = top[np.argsort(-scores[top])]
        hits = [(int(rows[i]), float(scores[i])) for i in top]
        if len(scores) < MIN_POPULATION:
            return hits, None
        mean, std = float(scores.mean()), float(scores.std()) or 1e-6
        z = (scores - mean) / std

        where = {int(r): i for i, r in enumerate(rows)}

        def z_of(rowid: int) -> Optional[float]:
            i = where.get(rowid)
            return None if i is None else float(z[i])
        return hits, z_of

    def _keyword(self, table: str, match: str, depth: int) -> List[Tuple[int, float]]:
        if not match:
            return []
        try:
            with self._rlock:
                rows = self._rdb.execute(
                    "SELECT f.rowid, bm25(%s) FROM %s f JOIN units u ON u.rowid = f.rowid "
                    "WHERE %s MATCH ? AND u.expired_at IS NULL ORDER BY bm25(%s) LIMIT ?"
                    % (table, table, table, table), (match, depth)).fetchall()
        except sqlite3.OperationalError as e:
            logger.debug("recall: %s query refused: %s", table, e)
            return []
        return [(int(r[0]), -float(r[1])) for r in rows]

    def _in_window(self, window: Tuple[float, float], arms: Dict[str, List[Tuple[int, float]]],
                   depth: int) -> List[Tuple[int, float]]:
        """The window's units, best first by how the other arms ranked them,
        then the rest of the window newest first: a question that names a
        time and few words ("what did I do last weekend?") still reaches
        what was said then."""
        with self._rlock:
            rows = self._rdb.execute(
                "SELECT rowid FROM units WHERE at >= ? AND at < ? AND expired_at IS NULL "
                "ORDER BY at DESC LIMIT ?", (window[0], window[1], depth * 4)).fetchall()
        inside = {r[0] for r in rows}
        if not inside:
            return []
        best: Dict[int, int] = {}
        for hits in arms.values():
            for rank, (rowid, _) in enumerate(hits):
                if rowid in inside:
                    best[rowid] = min(best.get(rowid, rank), rank)
        ranked = sorted(best, key=lambda r: best[r])
        ranked += [r[0] for r in rows if r[0] not in best]
        return [(r, 0.0) for r in ranked[:depth]]

    def _additive(self, query: str, arms: Dict[str, List[Tuple[int, float]]], z_of,
                  candidates: Dict[int, float]) -> Dict[int, float]:
        """mem0's additive scoring over every candidate any arm found:
        (semantic + keyword) / 2, each in 0–1 (see FUSION)."""
        n = len(_text.terms(query)) or 1
        mid, steep = bm25_params(n)
        kw: Dict[int, float] = {}
        keep: Set[int] = set()
        for arm in ("keyword", "trigram"):
            for rank, (rowid, raw) in enumerate(arms.get(arm, [])):
                kw[rowid] = max(kw.get(rowid, 0.0), sigmoid(steep * (raw - mid)))
                if rank < KW_KEEP:
                    keep.add(rowid)
        out: Dict[int, float] = {}
        for rowid in candidates:
            z = z_of(rowid)
            sem = sigmoid(Z_STEEP * (z - Z_MID)) if z is not None else 0.0
            k = kw.get(rowid, 0.0)
            if sem < SEM_FLOOR and k < KW_RESCUE and rowid not in keep:
                continue
            out[rowid] = (sem + k) / 2.0
        return out

    # ------------------------------------------------------------ search --

    def search(self, query: str, *, now: Optional[float] = None, depth: int = ARM_DEPTH,
               limit: int = 20, kinds: Optional[Sequence[str]] = None,
               per_thread: int = 0) -> List[Hit]:
        """The best ``limit`` units for ``query``, fused across arms.
        ``per_thread`` > 0 puts the best that many of each conversation
        first and the rest after them, in score order: an answer spread over
        several conversations is not crowded out by one long conversation
        that matches every word, and what is left of the budget still goes
        to the best passages (a hard cap measured worse: it hid the second
        and third round of an answer inside one conversation)."""
        now = time.time() if now is None else now
        arms: Dict[str, List[Tuple[int, float]]] = {}
        z_of = None
        try:
            arms["semantic"], z_of = self._semantic_scan(query, depth)
        except Exception as e:  # noqa: BLE001 — a failing embedder costs one arm, not the search
            logger.warning("recall: semantic arm failed: %s: %s", type(e).__name__, e)
        arms["keyword"] = self._keyword("units_fts", _text.fts_match(query), depth)
        arms["trigram"] = self._keyword("units_tri", _text.trigram_match(query), depth) \
            if _text.has_hebrew(query) else []
        window = _text.when(query, now) if WHEN_BOOST else None
        if window is not None:
            arms["when"] = self._in_window(window, arms, depth)
        fused: Dict[int, float] = {}
        ranks: Dict[int, Dict[str, int]] = {}
        for arm, hits in arms.items():
            for rank, (rowid, _) in enumerate(hits, start=1):
                fused[rowid] = fused.get(rowid, 0.0) + 1.0 / (RRF_K + rank)
                ranks.setdefault(rowid, {})[arm] = rank
        scored = FUSION == "additive" and bool(z_of)
        if scored:
            fused = self._additive(query, arms, z_of, fused)
        if not fused:
            return []
        with self._rlock:
            rows = self._rdb.execute(
                "SELECT rowid, id, kind, text, at, thread FROM units WHERE rowid IN (%s)"
                % ",".join("?" * len(fused)), list(fused)).fetchall()
        out: List[Hit] = []
        for rowid, uid, kind, txt, at, thread in rows:
            if kinds and kind not in kinds:
                continue
            age_days = max(0.0, (now - at) / 86400.0)
            recency = max(0.1, 1.0 - age_days / RECENCY_DAYS)
            score = fused[rowid] * (1.0 + RECENCY_ALPHA * (recency - 0.5))
            if window is not None and window[0] <= at < window[1]:
                score *= 1.0 + WHEN_BOOST
            out.append(Hit(uid, kind, txt, at, thread, score, ranks[rowid], scored))
        out.sort(key=lambda h: -h.score)
        if per_thread > 0:
            seen: Dict[str, int] = {}
            first: List[Hit] = []
            rest: List[Hit] = []
            for h in out:
                n = seen.get(h.thread, 0)
                seen[h.thread] = n + 1
                (first if n < per_thread else rest).append(h)
            out = first + rest
        return out[:limit]


def sigmoid(x: float) -> float:
    return 1.0 / (1.0 + math.exp(-x))


def bm25_params(terms: int) -> Tuple[float, float]:
    """mem0's sigmoid midpoint and steepness for a query of ``terms`` words
    (mem0/utils/scoring.py get_bm25_params): longer queries score higher."""
    if terms <= 3:
        return 5.0, 0.7
    if terms <= 6:
        return 7.0, 0.6
    if terms <= 9:
        return 9.0, 0.5
    if terms <= 15:
        return 10.0, 0.5
    return 12.0, 0.5


def _quantise(vec) -> bytes:
    import numpy as np
    v = np.asarray(vec, dtype=np.float32)
    return np.clip(np.rint(v * 127.0), -127, 127).astype(np.int8).tobytes()


def stamp(epoch: float) -> str:
    """``2023-05-20 (Sat)``, UTC."""
    t = time.gmtime(epoch)
    return time.strftime("%Y-%m-%d (%a)", t)


#: Compact packing: past the first FULL_HITS, an assistant's part of a
#: passage is cut to this many characters. What the person said is what a
#: question about them needs, and it is short; Moe's replies are long, and
#: shown whole they let ~19 passages into a 6000-token block, which is not
#: enough for an answer spread over a dozen conversations.
FULL_HITS = 6
ASSISTANT_CHARS = 280


def compact(text: str, limit: int = ASSISTANT_CHARS) -> str:
    """``text`` with every ``Assistant:`` part cut to ``limit`` characters."""
    out: List[str] = []
    speaker = ""
    budget = 0
    for line in text.split("\n"):
        if line.startswith("User: "):
            speaker = "user"
        elif line.startswith("Assistant: "):
            speaker, budget = "assistant", limit
        if speaker != "assistant":
            out.append(line)
            continue
        if budget <= 0:
            continue
        if len(line) > budget:
            cut = line[:budget].rsplit(" ", 1)[0]
            out.append(cut + " …")
            budget = 0
        else:
            out.append(line)
            budget -= len(line) + 1
    return "\n".join(out)


def select(hits: Sequence[Hit], budget_tokens: int, *, full: int = FULL_HITS,
           assistant_chars: int = ASSISTANT_CHARS) -> List[Hit]:
    """The hits that fit ``budget_tokens``, best first, the ones past ``full``
    compacted. Order is kept; nothing is cut mid-passage except replies."""
    budget = budget_tokens * CHARS_PER_TOKEN
    chosen: List[Hit] = []
    used = 0
    for i, h in enumerate(hits):
        shown = h if i < full or assistant_chars <= 0 else Hit(
            h.id, h.kind, compact(h.text, assistant_chars), h.at, h.thread, h.score, h.arms, h.scored)
        cost = len(shown.text) + 24
        if used + cost > budget:
            continue
        chosen.append(shown)
        used += cost
    return chosen


def pack(hits: Sequence[Hit], budget_tokens: int, *, now: Optional[float] = None,
         header: bool = True, full: int = FULL_HITS) -> str:
    """The block the model reads: the best hits that fit ``budget_tokens``,
    shown in the order they were said, each with its date. "" when none fit."""
    chosen = select(hits, budget_tokens, full=full)
    if not chosen:
        return ""
    chosen.sort(key=lambda h: (h.at, h.id))
    lines = []
    if header and now is not None:
        lines.append("Today is %s." % stamp(now))
    for h in chosen:
        when = stamp(h.at) if now is None else "%s, %s" % (stamp(h.at), _text.ago(h.at, now))
        lines.append("[%s]\n%s" % (when, h.text))
    return "\n\n".join(lines)
