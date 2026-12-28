"""The Mac's half of carrying a conversation on (moeledger/resume.py): "pick
up what we were doing on Telegram", said at the Mac, hands the agent the end
of Away's conversation, read from this Mac's own ledger copy.

Offered only on a Mac linked to Away — a Mac with no other side pays no
tool-schema budget for it — and refused to a background job or a group chat.
"""

import json
import time
import uuid

import pytest

import claimstore
from claimstore.store import ClaimStore
from moeledger import threadcrypto
from moeledger.records import format_timestamp
from moeledger.vault import Keyring

TOOL = "moe_continue_conversation"


@pytest.fixture
def mac(hermes_home, ledger_dir, moe_home, monkeypatch):
    """A Mac ledger holding one Away conversation, and its thread key."""
    monkeypatch.setattr(claimstore, "_config",
                        lambda: {"ledger_dir": str(ledger_dir), "targets": ["memory", "user"]})
    ledger_dir.mkdir(parents=True, exist_ok=True)
    (ledger_dir / "device.json").write_text(json.dumps({"id": "mac-9f3c1a2b"}), encoding="utf-8")
    keyring = Keyring(ledger_dir / "thread-keys.json")
    thread = str(uuid.uuid4()).upper()
    key = keyring.mint_key(thread)
    away = ClaimStore(ledger_dir, device="hermes-AWAY0001", state_dir=hermes_home / "away")
    now = time.time() - 1800
    for i, (role, text) in enumerate([("you", "find me a plumber for Thursday"),
                                      ("moe", "Two are free Thursday: Ace at 10, Rossi at 2")]):
        at = format_timestamp(now + i)
        away.append("turn", threadcrypto.turn_body(thread, at, str(uuid.uuid4()), role, at,
                                                   text, key), at=now + i)
    return {"thread": thread, "moe_home": moe_home}


def _linked(moe_home):
    (moe_home / "cloud").mkdir(parents=True, exist_ok=True)
    (moe_home / "cloud" / "credential.json").write_text("{}", encoding="utf-8")


def _provider(hermes_home, **kwargs):
    p = claimstore.ClaimStoreProvider()
    init = dict(hermes_home=str(hermes_home), platform="api_server", agent_context="primary")
    init.update(kwargs)
    p.initialize("s1", **init)
    return p


def test_a_mac_without_away_is_offered_nothing(mac, hermes_home):
    # Recall's own search tool is there on every device; the carry-on is not.
    assert TOOL not in [s["name"] for s in _provider(hermes_home).get_tool_schemas()]


def test_a_linked_mac_carries_on_aways_conversation(mac, hermes_home):
    _linked(mac["moe_home"])
    p = _provider(hermes_home)
    assert [s["name"] for s in p.get_tool_schemas()] == ["moe_recall", TOOL]
    out = json.loads(p.handle_tool_call(TOOL, {}))
    assert out["ok"] and out["conversation"] == mac["thread"] and out["where"] == "away"
    assert "Person: find me a plumber for Thursday" in out["text"]
    assert "Moe: Two are free Thursday: Ace at 10, Rossi at 2" in out["text"]
    assert "stay in this conversation" in out["note"]


def test_a_background_job_is_refused(mac, hermes_home):
    _linked(mac["moe_home"])
    raw = _provider(hermes_home, agent_context="cron").handle_tool_call(TOOL, {})
    assert "plumber" not in raw and json.loads(raw)["error"] == "refused"


def test_a_group_chat_is_refused(mac, hermes_home):
    _linked(mac["moe_home"])
    raw = _provider(hermes_home, platform="telegram",
                    chat_type="group").handle_tool_call(TOOL, {})
    assert "plumber" not in raw and json.loads(raw)["error"] == "refused"
