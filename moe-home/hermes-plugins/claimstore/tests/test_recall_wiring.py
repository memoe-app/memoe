"""Recall inside the claimstore provider (docs/RECALL.md, slice A2): the index
is fed from the ledger, prefetch adds earlier conversations, the tool reads
them, and none of it outlives "off" or reaches a chat that is not remembered.
"""

import json
import time
import uuid

import pytest

import claimstore
from claimstore import recall_wiring
from claimstore.store import ClaimStore
from moeledger import threadcrypto
from moeledger.records import format_timestamp
from moeledger.vault import Keyring


@pytest.fixture
def mac(hermes_home, ledger_dir, moe_home, monkeypatch):
    section = {"ledger_dir": str(ledger_dir), "targets": ["memory", "user"]}
    monkeypatch.setattr(claimstore, "_config", lambda: section)
    ledger_dir.mkdir(parents=True, exist_ok=True)
    (ledger_dir / "device.json").write_text(json.dumps({"id": "mac-9f3c1a2b"}), encoding="utf-8")
    keyring = Keyring(ledger_dir / "thread-keys.json")
    writer = ClaimStore(ledger_dir, device="hermes-AWAY0001", state_dir=hermes_home / "away")
    base = time.time() - 86400 * 3

    def say(thread, pairs, at=base):
        key = keyring.key(thread) or keyring.mint_key(thread)
        for i, (role, words) in enumerate(pairs):
            stamp = format_timestamp(at + i)
            writer.append("turn", threadcrypto.turn_body(thread, stamp, str(uuid.uuid4()), role,
                                                         stamp, words, key), at=at + i)

    old = str(uuid.uuid4()).upper()
    say(old, [("you", "my landlord Mr. Okafor raised the rent to 2400"),
              ("moe", "Noted: rent is now 2400 a month.")])
    return {"say": say, "old": old, "section": section, "writer": writer,
            "ledger_dir": ledger_dir}


@pytest.fixture(autouse=True)
def no_worker_thread(monkeypatch):
    """The tests step the service themselves; a live worker stepping it too
    would race them. ``start`` still becomes the feeder (and is recorded),
    it just runs no thread."""
    from claimstore.recall import service
    started = []

    def start(self):
        started.append(self)
        if self.index.get_meta("feed") != service._feed.FEED_VERSION:
            self.index.reset()
            self.index.set_meta("feed", service._feed.FEED_VERSION)
    monkeypatch.setattr(service.Service, "start", start)
    recall_wiring._services.clear()
    return started


def _provider(hermes_home, **kwargs):
    p = claimstore.ClaimStoreProvider()
    init = dict(hermes_home=str(hermes_home), platform="api_server", agent_context="primary")
    init.update(kwargs)
    p.initialize("s1", **init)
    return p


def _settle(p):
    for _ in range(10):
        stats = p._recall.step()
        if not stats.get("deferred"):
            return stats


def test_prefetch_brings_back_an_earlier_conversation(mac, hermes_home):
    p = _provider(hermes_home)
    try:
        _settle(p)
        block = p.prefetch("what did my landlord Okafor do with the rent?")
        assert "FROM EARLIER CONVERSATIONS" in block
        assert "raised the rent to 2400" in block
    finally:
        p.shutdown()


def test_the_tool_returns_dated_passages(mac, hermes_home):
    p = _provider(hermes_home)
    try:
        _settle(p)
        out = json.loads(p.handle_tool_call("moe_recall", {"query": "Okafor rent"}))
        assert out["passages"] and "2400" in out["passages"][0]["text"]
        assert out["passages"][0]["conversation"] == "ledger-" + mac["old"]
        assert out["passages"][0]["date"][:4].isdigit()
        assert json.loads(p.handle_tool_call("moe_recall", {}))["error"] == "bad_args"
    finally:
        p.shutdown()


def test_the_conversation_in_flight_is_not_handed_back(mac, hermes_home):
    p = _provider(hermes_home)
    try:
        _settle(p)
        assert recall_wiring.current_thread(p, "ledger-" + mac["old"].lower()) == mac["old"].lower()
        # The mirror lower-cases the id; the ledger's is upper-case.
        block = recall_wiring.prefetch_block(p, "Okafor rent", "ledger-" + mac["old"].lower())
        assert block == ""
        assert "2400" in recall_wiring.prefetch_block(p, "Okafor rent", "ledger-OTHER")
    finally:
        p.shutdown()


def test_a_mac_session_maps_to_its_thread_through_brain_sessions(mac, hermes_home):
    p = _provider(hermes_home)
    try:
        ids = [r["id"] for r in p._store.records() if r.get("kind") == "turn"]
        (mac["ledger_dir"] / "brain-sessions.json").write_text(
            json.dumps({"version": 1, "sessions": {"sess-x": ids[:1]}}), encoding="utf-8")
        assert recall_wiring.current_thread(p, "sess-x") == mac["old"]
        assert recall_wiring.current_thread(p, "sess-unknown") == ""
    finally:
        p.shutdown()


def test_a_chat_that_is_not_remembered_reaches_into_nothing(mac, hermes_home, monkeypatch):
    p = _provider(hermes_home)
    try:
        _settle(p)
        monkeypatch.setattr(claimstore.learn_turn, "no_memory", lambda: True)
        assert "2400" not in p.prefetch("what did my landlord Okafor do with the rent?")
    finally:
        p.shutdown()


def test_recall_off_means_no_index_no_tool(mac, hermes_home):
    mac["section"]["recall"] = False
    p = _provider(hermes_home)
    try:
        assert p._recall is None
        assert "moe_recall" not in [s["name"] for s in p.get_tool_schemas()]
        assert "2400" not in p.prefetch("what did my landlord Okafor do with the rent?")
        assert not (mac["ledger_dir"].parent / "recall" / "index.sqlite").exists()
    finally:
        p.shutdown()


def test_a_helper_session_searches_but_never_feeds(mac, hermes_home, no_worker_thread):
    p = _provider(hermes_home, agent_context="subagent")
    try:
        assert p._recall is not None and no_worker_thread == []
    finally:
        p.shutdown()


def test_sessions_in_one_process_share_one_service(mac, hermes_home, no_worker_thread):
    a = _provider(hermes_home)
    b = _provider(hermes_home)
    try:
        assert a._recall is b._recall
        a.shutdown()
        assert b._recall.index.count() >= 0          # still open for the other
    finally:
        b.shutdown()


def test_the_tool_refuses_in_a_chat_that_is_not_remembered(mac, hermes_home, monkeypatch):
    p = _provider(hermes_home)
    try:
        _settle(p)
        monkeypatch.setattr(claimstore.learn_turn, "no_memory", lambda: True)
        raw = p.handle_tool_call("moe_recall", {"query": "Okafor rent"})
        assert "2400" not in raw and json.loads(raw)["error"] == "refused"
    finally:
        p.shutdown()


def test_background_thinking_off_means_recall_off(mac, hermes_home, monkeypatch):
    class Deliver(object):
        @staticmethod
        def read_config():
            return {"backgroundThinking": False}

    class Sweep(object):
        _deliver = Deliver()
    monkeypatch.setattr(claimstore, "_sweep_module", lambda: Sweep())
    p = _provider(hermes_home)
    try:
        assert p._recall is None
        assert "2400" not in p.prefetch("what did my landlord Okafor do with the rent?")
    finally:
        p.shutdown()


def test_the_index_is_a_cache_beside_the_ledger(mac, hermes_home):
    p = _provider(hermes_home)
    try:
        _settle(p)
        path = mac["ledger_dir"].parent / "recall" / "index.sqlite"
        assert path.is_file() and (path.stat().st_mode & 0o777) == 0o600
    finally:
        p.shutdown()
    path.unlink()
    for extra in path.parent.glob("index.sqlite-*"):
        extra.unlink()
    p = _provider(hermes_home)       # deleted: rebuilt from the ledger, nothing lost
    try:
        _settle(p)
        assert "2400" in p.prefetch("what did my landlord Okafor do with the rent?")
    finally:
        p.shutdown()


def test_a_thread_deleted_on_the_ledger_leaves_recall(mac, hermes_home):
    p = _provider(hermes_home)
    try:
        _settle(p)
        assert "2400" in p.prefetch("Okafor rent landlord")
        mac["writer"].append("thread.delete", {"thread": mac["old"]}, at=time.time())
        _settle(p)
        assert "2400" not in p.prefetch("Okafor rent landlord")
    finally:
        p.shutdown()


def test_a_remembered_fact_is_recalled_and_a_retracted_one_is_not(mac, hermes_home):
    p = _provider(hermes_home)
    try:
        _settle(p)
        p.on_memory_write("add", "memory", "The person's dentist is Dr. Lavender in Teaneck", {})
        _settle(p)
        out = json.loads(p.handle_tool_call("moe_recall", {"query": "dentist Lavender"}))
        facts = [x for x in out["passages"] if x.get("kind") == "remembered fact"]
        assert facts and "Lavender" in facts[0]["text"] and "conversation" not in facts[0]
        p.on_memory_write("remove", "memory", "The person's dentist is Dr. Lavender in Teaneck", {})
        _settle(p)
        out = json.loads(p.handle_tool_call("moe_recall", {"query": "dentist Lavender"}))
        assert not [x for x in out["passages"] if "Lavender" in x["text"]]
    finally:
        p.shutdown()


def test_a_small_mac_gets_keyword_recall_unless_it_asks_for_the_model(tmp_path, monkeypatch):
    from claimstore.recall import embed
    monkeypatch.setattr(embed, "physical_memory_gb", lambda: 8.0)
    monkeypatch.setattr(recall_wiring, "_section", lambda: {})
    assert recall_wiring._embedder_loader(tmp_path) is None
    monkeypatch.setattr(recall_wiring, "_section", lambda: {"recall_embedder": "e5-small"})
    assert recall_wiring._embedder_loader(tmp_path) is not None
    monkeypatch.setattr(embed, "physical_memory_gb", lambda: 16.0)
    monkeypatch.setattr(recall_wiring, "_section", lambda: {})
    assert recall_wiring._embedder_loader(tmp_path) is not None


def test_turning_recall_off_takes_the_index_off_the_disk(mac, hermes_home):
    p = _provider(hermes_home)
    index_file = mac["ledger_dir"].parent / "recall" / "index.sqlite"
    try:
        _settle(p)
        assert p._recall.index.count()
        mac["section"]["recall"] = False          # switched off while running
        assert p._recall.step() == {"skipped": "off"}
        assert p._recall.index.count() == 0
    finally:
        p.shutdown()
    q = _provider(hermes_home)                    # and opened while off
    try:
        assert q._recall is None and not index_file.exists()
    finally:
        q.shutdown()


def test_away_from_the_mac_recall_waits_to_be_turned_on(mac, hermes_home, monkeypatch):
    monkeypatch.setattr(recall_wiring.sys, "platform", "linux")
    assert recall_wiring.enabled() is False
    mac["section"]["recall"] = True
    assert recall_wiring.enabled() is True


def test_a_dead_embedder_is_replaced_and_a_late_one_closed(tmp_path):
    from claimstore.recall import service

    class Child(object):
        model_id, dim = "fake@4", 4

        def __init__(self):
            self.closed = False
            self.up = True

        def alive(self):
            return self.up

        def close(self):
            self.closed = True

    made = []

    def load():
        made.append(Child())
        return made[-1], ""
    svc = service.Service(tmp_path / "i.sqlite", records=lambda: [], key_for=lambda t: None,
                          read_turn=lambda b, k: None, load_embedder=load)
    svc._load()
    dead = svc.index.embedder
    dead.up = False
    svc._maybe_load()
    assert svc.index.embedder is None and dead.closed
    assert svc._embed_state.startswith("failed")
    svc._stop.set()                               # stopped while a load was under way
    svc._load()
    assert made[-1].closed and svc.index.embedder is None


def test_small_talk_fetches_nothing_and_a_yeah_round_fills_nothing(tmp_path):
    from claimstore.recall import index, service
    svc = service.Service(tmp_path / "i.sqlite", records=lambda: [], key_for=lambda t: None,
                          read_turn=lambda b, k: None)
    now = time.time()
    svc.index.add([
        index.Unit(id="y", kind="chunk", text="User: Yeah\nAssistant: Sent the rent reminder to Okafor.",
                   at=now - 86400, thread="a"),
        index.Unit(id="r", kind="chunk", text="User: remind Okafor about the rent increase\n"
                   "Assistant: Done.", at=now - 86400, thread="b")])
    assert svc.block("yeah, yeah, just today's", now=now) == ""
    block = svc.block("what about the rent and Okafor?", now=now)
    assert "remind Okafor" in block and "User: Yeah" not in block
    # the tool, asked on purpose, still finds both
    assert {h.id for h in svc.search("rent Okafor", now=now)} == {"y", "r"}
    svc.stop()


def test_the_gate_lets_through_what_hermes_own_gate_must():
    from claimstore.recall import text
    for q in ["what's my name", "k8s", "ok so what's next", "What is my ethnicity?", "Okafor",
              "מה הכתובת שלי בשאמברי", "yes email to chaim", "what breed is my dog",
              "Tell me about Sarah", "Moe where is my passport", "What did Ty say?",
              "我的狗叫什么名字？", "犬の名前は？", "how was Nice?", "Rex"]:
        assert text.worth_searching(q), q
    for q in ["ok", "thanks!", "Yeah, yeah, yeah. Just today's", "sounds good", "lol",
              "ok cool thanks", "yes please"]:
        assert not text.worth_searching(q), q


def test_the_block_shows_nothing_under_its_floor_but_the_tool_does(tmp_path):
    from claimstore.recall import index, service
    svc = service.Service(tmp_path / "i.sqlite", records=lambda: [], key_for=lambda t: None,
                          read_turn=lambda b, k: None)
    weak = index.Hit("w", "chunk", "User: the garden lamp\nAssistant: ok", time.time(), "a", 0.3, {}, True)
    strong = index.Hit("s", "chunk", "User: Okafor raised the rent\nAssistant: noted", time.time(), "b", 0.8, {}, True)
    unscored = index.Hit("u", "chunk", "User: rent day is the first\nAssistant: ok", time.time(), "c", 0.01, {}, False)
    svc.search = lambda *a, **k: [strong, weak, unscored]
    block = svc.block("what about the rent and Okafor?")
    assert "Okafor raised" in block and "rent day" in block and "garden lamp" not in block
    svc.stop()
