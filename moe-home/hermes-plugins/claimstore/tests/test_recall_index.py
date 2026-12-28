"""Recall's index (docs/RECALL.md, slice A): arms, fusion, deletes, packing.

Every test here uses the hash embedder or none, so the suite needs no model
file and no onnxruntime. The real embedders are measured by the bake-off
(scripts/recall-eval/lme.py), not asserted here.
"""

import sqlite3
import time

import numpy
import pytest

from claimstore.recall import embed, index, text

DAY = 86400.0
NOW = 1_800_000_000.0


def unit(uid, words, days_ago=1.0, thread="t1", kind="chunk"):
    return index.Unit(id=uid, kind=kind, text=words, at=NOW - days_ago * DAY,
                      thread=thread, sources=[uid + "-rec"])


@pytest.fixture
def idx(tmp_path):
    ix = index.Index(tmp_path / "recall" / "index.sqlite", embedder=embed.HashEmbedder(64))
    yield ix
    ix.close()


def test_keyword_arm_finds_the_passage_with_the_words(idx):
    idx.add([unit("a", "User: my sister Dana moved to Lisbon in March"),
             unit("b", "User: the dishwasher is broken again"),
             unit("c", "User: what should I cook tonight")])
    hits = idx.search("where does Dana live now?", now=NOW)
    assert hits and hits[0].id == "a"
    assert "keyword" in hits[0].arms


def test_semantic_arm_runs_when_an_embedder_is_loaded(idx):
    idx.add([unit("a", "Lisbon Lisbon Lisbon trip"), unit("b", "tax forms due")])
    hits = idx.search("Lisbon", now=NOW)
    assert hits[0].id == "a"
    assert set(hits[0].arms) >= {"keyword", "semantic"}


def test_without_an_embedder_search_is_keyword_only(tmp_path):
    ix = index.Index(tmp_path / "i.sqlite")
    ix.add([unit("a", "the quarterly board meeting moved to Thursday")])
    hits = ix.search("when is the board meeting", now=NOW)
    assert [h.id for h in hits] == ["a"]
    assert list(hits[0].arms) == ["keyword"]


def test_punctuation_in_a_query_is_never_read_as_fts_syntax(tmp_path):
    ix = index.Index(tmp_path / "i.sqlite")          # keyword arm only
    ix.add([unit("a", 'he said NEAR the column text: banana')])
    # FTS5 syntax in what the person typed must be words, not operators:
    # unquoted, each of these is an error or a different query.
    for q in ['"NEAR banana', "NEAR(banana", "text: banana", "banana*", "^banana", 'ba"nana banana']:
        hits = ix.search(q, now=NOW)
        assert [h.id for h in hits] == ["a"], q
    assert text.fts_match("kiwi OR plum") == "\"kiwi\" OR \"plum\""   # the OR typed is a stopword, not an operator


def test_hebrew_prefix_is_found_through_the_trigram_arm(idx):
    idx.add([unit("a", "User: הפגישה עם דנה נדחתה ליום חמישי"),
             unit("b", "User: קניתי חלב ולחם")])
    hits = idx.search("מתי בפגישה?", now=NOW)
    assert hits and hits[0].id == "a"
    assert "trigram" in hits[0].arms


def test_recency_breaks_a_tie_toward_the_newer_passage(tmp_path):
    ix = index.Index(tmp_path / "i.sqlite")
    ix.add([unit("old", "favourite coffee shop is Blue Bottle", days_ago=300),
            unit("new", "favourite coffee shop is Blue Bottle", days_ago=2)])
    hits = ix.search("favourite coffee shop", now=NOW)
    assert hits[0].id == "new"


def test_add_is_idempotent_by_id(idx):
    assert idx.add([unit("a", "one"), unit("a", "one")]) == 1
    assert idx.add([unit("a", "one")]) == 0
    assert idx.count() == 1


def test_forget_thread_takes_every_derived_unit_and_its_vectors(idx):
    idx.add([unit("a", "secret plan alpha", thread="t-gone"),
             unit("b", "secret plan beta", thread="t-gone"),
             unit("c", "secret plan gamma", thread="t-kept")])
    assert idx.forget_thread("t-gone") == 2
    hits = idx.search("secret plan", now=NOW)
    assert [h.id for h in hits] == ["c"]
    # No orphaned vector survives the delete (the trigger), so the semantic
    # arm cannot return a rowid whose text is gone.
    left = idx._db.execute("SELECT count(*) FROM vecs").fetchone()[0]
    assert left == 1
    # And neither keyword index still holds the deleted words.
    assert idx._db.execute("SELECT count(*) FROM units_fts WHERE units_fts MATCH 'alpha'").fetchone()[0] == 0
    assert idx._db.execute("SELECT count(*) FROM units_tri WHERE units_tri MATCH 'alpha'").fetchone()[0] == 0


def test_forget_sources_matches_by_ledger_record(idx):
    idx.add([unit("a", "x one"), unit("b", "x two")])
    assert idx.forget_sources(["a-rec"]) == 1
    assert [h.id for h in idx.search("x one two", now=NOW)] == ["b"]


def test_forget_thread_with_no_name_deletes_nothing(idx):
    idx.add([index.Unit(id="a", kind="chunk", text="unthreaded", at=NOW, thread="")])
    assert idx.forget_thread("") == 0
    assert idx.count() == 1


def test_embed_missing_fills_units_added_while_no_embedder(tmp_path):
    path = tmp_path / "i.sqlite"
    ix = index.Index(path)
    ix.add([unit("a", "alpha"), unit("b", "beta")])
    ix.close()
    ix = index.Index(path, embedder=embed.HashEmbedder(32))
    assert ix.embed_missing() == 2
    assert ix.embed_missing() == 0
    assert "semantic" in ix.search("alpha", now=NOW)[0].arms


def test_a_model_switch_never_compares_vectors_of_two_models(tmp_path):
    path = tmp_path / "i.sqlite"
    ix = index.Index(path, embedder=embed.HashEmbedder(32))
    ix.add([unit("a", "alpha")])
    ix.close()
    ix = index.Index(path, embedder=embed.HashEmbedder(48))   # another model id, another width
    hits = ix.search("alpha", now=NOW)
    assert hits and "semantic" not in hits[0].arms          # no vector for this model yet
    ix.embed_missing()
    assert "semantic" in ix.search("alpha", now=NOW)[0].arms


def test_index_file_and_its_journal_and_folder_are_private(tmp_path):
    path = tmp_path / "recall" / "i.sqlite"
    ix = index.Index(path)
    ix.add([unit("a", "words")])
    for p in (path, path.with_name("i.sqlite-wal"), path.with_name("i.sqlite-shm")):
        assert (p.stat().st_mode & 0o777) == 0o600, p
    assert (path.parent.stat().st_mode & 0o777) == 0o700
    ix.close()


def test_a_forgotten_conversation_leaves_no_words_on_disk(tmp_path):
    path = tmp_path / "i.sqlite"
    ix = index.Index(path, embedder=embed.HashEmbedder(16))
    ix.add([unit("a", "zebracorn-secret-marker " * 20, thread="gone"),
            unit("b", "ordinary words", thread="kept")])
    ix._db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    ix.forget_thread("gone")
    ix.close()
    raw = b"".join(p.read_bytes() for p in tmp_path.iterdir() if p.is_file())
    assert b"zebracorn" not in raw


def test_a_failed_embedding_keeps_the_units_and_fills_them_later(tmp_path):
    class Flaky(embed.HashEmbedder):
        broken = True

        def embed_documents(self, texts):
            if self.broken:
                raise RuntimeError("model went away")
            return super().embed_documents(texts)
    emb = Flaky(16)
    ix = index.Index(tmp_path / "i.sqlite", embedder=emb)
    ix.replace_thread("t1", [unit("old", "the old round")])
    added, removed = ix.replace_thread("t1", [unit("new", "the new round words")])
    assert (added, removed) == (1, 1)
    assert [h.id for h in ix.search("new round words", now=NOW)] == ["new"]
    emb.broken = False
    assert ix.embed_missing() == 1          # the old round is gone; only the new one waits
    assert "semantic" in ix.search("new round words", now=NOW)[0].arms


def test_a_search_is_not_held_behind_an_embedding(tmp_path):
    import threading
    started = threading.Event()

    class Slow(embed.HashEmbedder):
        def embed_documents(self, texts):
            started.set()
            time.sleep(1.5)
            return super().embed_documents(texts)
    ix = index.Index(tmp_path / "i.sqlite", embedder=Slow(16))
    ix.add([unit("a", "already indexed words")], vectors=[ix.embedder._vec("already indexed words")])
    t = threading.Thread(target=ix.add, args=([unit("b", "being embedded now")],))
    t.start()
    started.wait(2)
    t0 = time.monotonic()
    ix.search("already indexed", now=NOW)
    assert time.monotonic() - t0 < 0.5
    t.join()


def test_the_vector_matrix_follows_writes_without_a_reload(tmp_path):
    ix = index.Index(tmp_path / "i.sqlite", embedder=embed.HashEmbedder(16))
    ix.add([unit("a", "alpha words")])
    ix.search("alpha", now=NOW)                     # loads the matrix
    loaded = ix._matrix
    ix.add([unit("b", "beta words")])
    assert ix._matrix is not loaded and len(ix._matrix_rows) == 2
    ix.forget_thread("t1")
    assert ix.search("beta", now=NOW) == [] or all(h.id not in ("a", "b") for h in ix.search("beta", now=NOW))


def test_another_connections_writes_are_seen(tmp_path):
    path = tmp_path / "i.sqlite"
    reader = index.Index(path, embedder=embed.HashEmbedder(16))
    writer = index.Index(path, embedder=embed.HashEmbedder(16))
    reader.search("gamma", now=NOW)
    writer.add([unit("g", "gamma ray words")])
    assert "semantic" in reader.search("gamma ray", now=NOW)[0].arms


def test_a_failing_embedder_costs_the_semantic_arm_not_the_search(tmp_path):
    class Broken(embed.HashEmbedder):
        def embed_query(self, text):
            raise RuntimeError("model went away")
    ix = index.Index(tmp_path / "i.sqlite", embedder=Broken(16))
    ix.add([unit("a", "dentist appointment tuesday")])
    assert [h.id for h in ix.search("dentist appointment", now=NOW)] == ["a"]


def test_pack_dates_every_passage_orders_by_time_and_keeps_to_budget():
    hits = [index.Hit("n", "chunk", "newer words", NOW - 1 * DAY, "t", 0.9),
            index.Hit("o", "chunk", "older words", NOW - 40 * DAY, "t", 0.5),
            index.Hit("big", "chunk", "x" * 10_000, NOW, "t", 0.8)]
    block = index.pack(hits, budget_tokens=200, now=NOW)
    assert block.startswith("Today is ")
    assert block.index("older words") < block.index("newer words")
    assert "x" * 100 not in block                     # over budget: skipped, not truncated
    assert block.count("[20") == 2


def test_pack_of_nothing_is_empty():
    assert index.pack([], 1000, now=NOW) == ""


# ----------------------------------------------------------------- text --

def test_terms_drop_stopwords_and_cap():
    assert text.terms("What did I tell you about my sister?") == ["sister"]
    assert len(text.terms(" ".join("w%d" % i for i in range(40)))) == text.MAX_TERMS


def test_rounds_group_a_question_with_its_replies():
    turns = [text.Turn("user", "hi"), text.Turn("assistant", "hello"),
             text.Turn("assistant", "more"), text.Turn("user", "bye"), text.Turn("assistant", "")]
    got = text.rounds(turns)
    assert [[t.text for t in r] for r in got] == [["hi", "hello", "more"], ["bye"]]


def test_a_long_reply_is_split_and_every_piece_carries_the_question():
    rnd = [text.Turn("user", "Give me a packing list for Iceland in winter"),
           text.Turn("assistant", ("Bring thermal layers and a waterproof shell. " * 120))]
    pieces = text.chunk_round(rnd)
    assert len(pieces) > 1
    assert all(len(p.text) <= text.CHUNK_CHARS + text.CARRY_CHARS + 20 for p in pieces)
    assert all("Iceland" in p.text for p in pieces)
    assert pieces[0].roles == "both"


def test_a_short_round_is_one_piece_labelled_by_speaker():
    pieces = text.chunk_round([text.Turn("user", "ping"), text.Turn("assistant", "pong")])
    assert [p.text for p in pieces] == ["User: ping\nAssistant: pong"]


def test_load_reports_why_instead_of_raising(tmp_path):
    emb, why = embed.load(tmp_path, "harrier-270m")
    assert emb is None and "not on this device" in why
    emb, why = embed.load(tmp_path, "no-such-model")
    assert emb is None and "no embedder" in why


def test_the_embedder_in_its_own_process_answers_like_the_one_in_this(tmp_path):
    here = embed.HashEmbedder(16)
    child = embed.RemoteEmbedder(tmp_path, "hash:16", batch=2)
    try:
        assert child.dim == 16
        texts = ["one", "two words", "three more words"]
        assert numpy.allclose(child.embed_documents(texts), here.embed_documents(texts))
        assert numpy.allclose(child.embed_query("two"), here.embed_query("two"))
        pid = child._proc.pid
    finally:
        child.close()
    assert child._proc.poll() is not None, "closing must end the process, or its memory stays taken"
    with pytest.raises(Exception):
        child.embed_query("after close")


def test_a_search_never_waits_for_a_write_in_progress(tmp_path):
    import threading
    path = tmp_path / "i.sqlite"
    ix = index.Index(path)
    ix.add([unit("a", "already indexed words")])
    other = sqlite3.connect(str(path), timeout=10)
    other.execute("BEGIN IMMEDIATE")              # another process holds the write lock
    blocked = threading.Thread(target=ix.add, args=([unit("b", "waiting to be written")],))
    blocked.start()
    time.sleep(0.3)                               # ix's writer now waits inside the lock
    t0 = time.monotonic()
    assert [h.id for h in ix.search("already indexed", now=NOW)] == ["a"]
    assert time.monotonic() - t0 < 0.5
    other.execute("COMMIT")
    blocked.join(5)
    assert [h.id for h in ix.search("waiting written", now=NOW)] == ["b"]


def test_writes_of_its_own_do_not_hide_anothers(tmp_path):
    path = tmp_path / "i.sqlite"
    a = index.Index(path, embedder=embed.HashEmbedder(16))
    b = index.Index(path, embedder=embed.HashEmbedder(16))
    a.add([unit("x", "xylophone words")])
    a.search("xylophone", now=NOW)                # a's matrix is loaded
    b.add([unit("g", "gamma ray burst")])         # the other process writes…
    a.add([unit("y", "yodel words")])             # …then a writes, and must not adopt it
    hit = [h for h in a.search("gamma ray burst", now=NOW) if h.id == "g"]
    assert hit and "semantic" in hit[0].arms


def test_a_purge_a_reader_blocked_is_finished_later(tmp_path):
    path = tmp_path / "i.sqlite"
    ix = index.Index(path)
    ix.add([unit("a", "zebracorn words " * 30, thread="gone")])
    reader = sqlite3.connect(str(path))
    reader.execute("BEGIN")
    reader.execute("SELECT count(*) FROM units").fetchone()     # holds a snapshot
    ix._db.execute("PRAGMA busy_timeout=100")
    ix.forget_thread("gone")
    assert ix._purge_pending
    reader.execute("COMMIT")
    reader.close()
    assert ix.settle() and not ix._purge_pending
    ix.close()
    raw = b"".join(p.read_bytes() for p in tmp_path.iterdir() if p.is_file())
    assert b"zebracorn" not in raw


def test_a_wedged_embedder_is_ended_instead_of_holding_every_search(tmp_path, monkeypatch):
    monkeypatch.setattr(embed.RemoteEmbedder, "QUERY_TIMEOUT_S", 0.5)
    child = embed.RemoteEmbedder(tmp_path, "hash-wedged:16")
    try:
        t0 = time.monotonic()
        with pytest.raises(TimeoutError):
            child.embed_query("anything")
        assert time.monotonic() - t0 < 2
        time.sleep(0.2)
        assert not child.alive()
        ix = index.Index(tmp_path / "i.sqlite", embedder=child)
        ix._db.execute("INSERT INTO units(id, kind, text, at) VALUES ('a', 'chunk', 'keyword words', 1)")
        assert [h.id for h in ix.search("keyword", now=NOW)] == ["a"]   # the other arms answer
    finally:
        child.close()


def test_the_sentencepiece_ids_are_xlmr_fairseq_ids():
    """The mapping the e5 tokenizer swap rests on, without the model: <s> and
    </s> around the pieces, every piece shifted by one, unknown → 3, the body
    cut so the whole is max_tokens long, and whitespace collapsed."""
    class Pieces(object):
        def encode(self, texts):
            return [[0 if w == "zzz" else len(w) + 10 for w in t.split()] for t in texts]
    e = embed.OnnxEmbedder.__new__(embed.OnnxEmbedder)
    e.spec = embed.SPECS["e5-small"]
    e._spm, e._tok = Pieces(), None
    assert e._encode(["ab  zzz cde  "]) == [[0, 13, 3, 14, 2]]
    long = e._encode(["w " * 2000])[0]
    assert len(long) == e.spec.max_tokens and long[0] == 0 and long[-1] == 2


def test_a_window_a_question_names_favours_what_was_said_then(tmp_path, monkeypatch):
    monkeypatch.setattr(index, "WHEN_BOOST", 1.0)
    ix = index.Index(tmp_path / "i.sqlite")
    day = 86400.0
    ix.add([unit("old", "bought a new lamp for the office", days_ago=200),
            unit("recent", "bought a new lamp for the hall", days_ago=40)])
    hits = ix.search("what lamp did I buy last month", now=NOW)
    assert hits[0].id == "recent" and "when" in hits[0].arms
    monkeypatch.setattr(index, "WHEN_BOOST", 0.0)
    assert "when" not in ix.search("what lamp did I buy last month", now=NOW)[0].arms


def test_passages_say_how_long_ago(tmp_path):
    from claimstore.recall import text as t
    assert t.ago(NOW - 3 * 86400, NOW) == "3 days ago"
    assert t.ago(NOW, NOW) == "today" and t.ago(NOW - 86400, NOW) == "yesterday"
    block = index.pack([index.Hit("a", "chunk", "User: hi", NOW - 80 * 86400, "t", 1.0, {})], 100, now=NOW)
    assert "80 days ago" in block


def test_when_reads_the_common_ways_of_naming_a_time():
    import calendar
    from claimstore.recall import text as t
    now = float(calendar.timegm((2026, 12, 25, 15, 0, 0)))
    day = lambda w: time.strftime("%Y-%m-%d", time.gmtime(w))
    assert t.when("what did we decide about pricing", now) is None
    assert t.when("may I ask about the rent", now) is None          # "may" the verb
    s, e = t.when("what happened in October", now)
    assert day(s) <= "2026-10-01" and day(e) >= "2026-10-31"
    s, e = t.when("two weeks ago", now)
    assert day(s) <= "2026-12-11" <= day(e)
    s, e = t.when("on 2026-10-06", now)
    assert day(s) <= "2026-10-06" < day(e)


def test_bm25_params_are_mem0s():
    # mem0/utils/scoring.py get_bm25_params, copied (Apache-2.0)
    assert [index.bm25_params(n) for n in (1, 3, 4, 6, 7, 9, 10, 15, 16)] == [
        (5.0, 0.7), (5.0, 0.7), (7.0, 0.6), (7.0, 0.6), (9.0, 0.5), (9.0, 0.5),
        (10.0, 0.5), (10.0, 0.5), (12.0, 0.5)]


def filler_memory(tmp_path, monkeypatch):
    monkeypatch.setattr(index, "FUSION", "additive")
    ix = index.Index(tmp_path / "i.sqlite", embedder=embed.HashEmbedder(384))
    words = ("garden lamp river coffee ticket paint window bread laptop train sofa "
             "mirror candle jacket pillow kettle bottle helmet carpet basket").split()
    ix.add([unit("f%d" % i, "%s %s %s" % (words[i % 20], words[(i * 7) % 20], words[(i * 3) % 20]))
            for i in range(200)]
           + [unit("rent", "the landlord Okafor raised the rent to 2400 dollars")])
    return ix


def test_additive_scores_a_true_match_high_and_the_rest_low(tmp_path, monkeypatch):
    ix = filler_memory(tmp_path, monkeypatch)
    hits = ix.search("how much rent does Okafor want", now=NOW)
    assert hits[0].id == "rent" and hits[0].scored
    assert hits[0].score >= 0.6 > max([h.score for h in hits[1:]] or [0])


def test_additive_shows_nothing_strong_for_a_question_memory_cannot_answer(tmp_path, monkeypatch):
    ix = filler_memory(tmp_path, monkeypatch)
    assert all(h.score < 0.6 for h in ix.search("what is my passport number", now=NOW))


def test_without_an_embedder_it_is_rank_fusion_and_unscored(tmp_path, monkeypatch):
    monkeypatch.setattr(index, "FUSION", "additive")
    ix = index.Index(tmp_path / "i.sqlite")
    ix.add([unit("a", "dentist appointment tuesday")])
    hit = ix.search("dentist appointment", now=NOW)[0]
    assert hit.id == "a" and not hit.scored


def test_the_only_passage_naming_someone_is_never_dropped(tmp_path, monkeypatch):
    ix = filler_memory(tmp_path, monkeypatch)
    monkeypatch.setattr(index, "SEM_FLOOR", 1.01)       # meaning alone would drop everything
    assert [h.id for h in ix.search("Okafor", now=NOW)][:1] == ["rent"]
