"""The Mac's three verbs for the memory-key change (memkey.py, cli.py).

Falsifiers: reseal leaving a live claim only the old key opens; reseal
skipping a document because its hash had not moved; status counting a
confirmation sealed under the old key, or reporting machines it was never
told about; epoch-complete accepting the current key or a malformed
fingerprint.
"""

from __future__ import annotations

import base64
import json

import pytest

import claimstore
from claimstore import cli, memkey
from claimstore.store import ClaimStore
from moeledger import memepoch
from moeledger.documents import parse_document
from moeledger.vault import Keyring, key_fingerprint

OLD = bytes(range(32))
NEW = bytes(range(100, 132))


@pytest.fixture(autouse=True)
def no_real_moe_home(tmp_path, monkeypatch):
    monkeypatch.setenv("MOE_HOME", str(tmp_path / "moe"))


def changed_store(tmp_path, hermes_home):
    """A Mac that wrote a fact under OLD and then changed the key to NEW."""
    ledger = tmp_path / "moe" / "ledger"
    ClaimStore(ledger, device="mac-1", key=OLD).assert_claim("user", "Likes tea", source="user")
    (ledger / "thread-keys.json").write_text(json.dumps({
        "version": 1, "keys": {"moe:memory": base64.b64encode(NEW).decode()},
        "retired": {"moe:memory": [base64.b64encode(OLD).decode()]}}))
    return ClaimStore(ledger, device="mac-1", state_dir=hermes_home,
                      keyring=Keyring(ledger / "thread-keys.json"))


def run(capsys, store, *argv):
    code = cli.main(list(argv) + ["--json"], store=store)
    return code, json.loads(capsys.readouterr().out)


def test_reseal_reasserts_live_claims_under_the_new_key_and_rewrites_documents(tmp_path, hermes_home, capsys):
    (hermes_home / "SOUL.md").write_text("Be brief.")
    store = changed_store(tmp_path, hermes_home)
    code, out = run(capsys, store, "reseal-memory")
    assert code == 0 and out["ok"] is True and out["claims"] == 1
    assert ClaimStore(store.directory, device="mac-2", key=NEW).live("user") == ["Likes tea"]
    first = out["documents"]
    # Hashes unchanged now — a second reseal still writes every document.
    code, again = run(capsys, store, "reseal-memory")
    assert again["claims"] == 0 and again["documents"] == first
    soul = [r for r in store.records() if r.get("kind") == "document" and r["body"].get("name") == "soul"]
    assert soul and parse_document(soul[-1]["body"], [NEW]).text == "Be brief."


def test_reseal_without_a_key_fails(tmp_path, hermes_home, capsys):
    store = ClaimStore(tmp_path / "l", device="mac-1", state_dir=hermes_home)
    code, out = run(capsys, store, "reseal-memory")
    assert code == 1 and out["ok"] is False


def test_status_names_each_machine_and_counts_only_confirmations_under_the_current_key(
        tmp_path, hermes_home, capsys, monkeypatch):
    store = changed_store(tmp_path, hermes_home)
    for device, key in (("hermes-a", NEW), ("hermes-b", OLD)):
        ClaimStore(store.directory, device=device, key=key).append(
            "document", memepoch.epoch_body(key), after=[])
    monkeypatch.setattr(memkey, "cloud_devices", lambda: ["hermes-a", "hermes-b", "hermes-c"])
    code, out = run(capsys, store, "memory-epoch-status")
    assert code == 0 and out["current"] == key_fingerprint(NEW)
    assert out["machines"] == [{"device": "hermes-a", "confirmed": True},
                               {"device": "hermes-b", "confirmed": False},
                               {"device": "hermes-c", "confirmed": False}]


def test_status_with_no_away_lists_no_machines(tmp_path, hermes_home, capsys):
    store = changed_store(tmp_path, hermes_home)
    code, out = run(capsys, store, "memory-epoch-status")       # no cloud credential
    assert code == 0 and out["machines"] == []


def test_status_fails_when_the_edge_cannot_say(tmp_path, hermes_home, capsys, monkeypatch):
    store = changed_store(tmp_path, hermes_home)
    monkeypatch.setattr(memkey, "cloud_devices", lambda: None)
    code, out = run(capsys, store, "memory-epoch-status")
    assert code == 1 and out["ok"] is False


def test_epoch_complete_is_sealed_under_the_current_key(tmp_path, hermes_home, capsys):
    store = changed_store(tmp_path, hermes_home)
    old_fp = key_fingerprint(OLD)
    code, out = run(capsys, store, "memory-epoch-complete", old_fp)
    assert code == 0 and out == {"ok": True, "destroyed": old_fp}
    rec = [r for r in store.records() if r.get("kind") == "document"][-1]
    assert rec["body"]["name"] == memepoch.COMPLETE_DOCUMENT
    assert memepoch.completions(store.records(), [NEW]) == [old_fp]
    assert memepoch.completions(store.records(), [OLD]) == []


@pytest.mark.parametrize("fp", ["nothex", "ab" * 31])
def test_epoch_complete_refuses_a_malformed_fingerprint(tmp_path, hermes_home, capsys, fp):
    code, out = run(capsys, changed_store(tmp_path, hermes_home), "memory-epoch-complete", fp)
    assert code == 1 and out["ok"] is False


def test_epoch_complete_refuses_the_current_key(tmp_path, hermes_home, capsys):
    code, out = run(capsys, changed_store(tmp_path, hermes_home), "memory-epoch-complete",
                    key_fingerprint(NEW))
    assert code == 1 and out["ok"] is False
