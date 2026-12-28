"""The Mac's Python half of the memory-key change (docs/FORGET.md, "The
memory-key change"). The Swift app changes the key and drives the change;
these are the three things it asks of this plugin, through cli.py:

- ``reseal-memory``: every live claim only the old (now retired) key opens is
  asserted again under the new one, and every document this Mac writes is
  written again, so each newest copy opens under the new key;
- ``memory-epoch-status``: whether every Away machine has said it seals under
  the current key (``machine/memory-epoch``, moeledger/memepoch.py);
- ``memory-epoch-complete <old fp>``: the Mac's word that the old key is
  destroyed, for the machines to drop their copy.
"""

from __future__ import annotations

import json
import logging
from pathlib import Path
from typing import Any, Dict, List, Optional

logger = logging.getLogger(__name__)


def _lib():
    import claimstore
    lib = claimstore._moeledger()
    if lib is None:
        raise RuntimeError("no moeledger library")
    return lib


def _documents(home: Path):
    import claimstore
    lib = _lib()
    sources = lib.documents.Sources(home, claimstore._default_moe_home(), config_path=home / "config.yaml")
    state = lib.documents.State(home / claimstore.DOCUMENTS_STATE)
    return lib.documents, sources, state


def reseal(store, home: Path) -> Dict[str, Any]:
    """Claims re-asserted and documents rewritten under the current key."""
    if store.key is None:
        raise RuntimeError("no memory key")
    claims = store.reassert_retired()
    docs, sources, state = _documents(home)
    lib = _lib()
    # names=None is every name this Mac writes — the capability tables and
    # the skills included, which session start leaves for later.
    written = docs.write_documents(
        sources, state, store.key,
        lambda body: store.append(lib.records.KIND_DOCUMENT, body, after=store.frontier()),
        names=None, force=True)
    return {"claims": len(claims), "documents": len(written)}


def cloud_devices(moe_home: Optional[Path] = None) -> Optional[List[str]]:
    """The tenant's machines, from the edge (``runtime: "cloud"``, not
    revoked). [] when this Mac has no Away at all; None when it has one and
    the edge could not be asked — which is not the same answer, because
    "no machine" is what lets the old key be destroyed."""
    import claimstore
    home = moe_home or claimstore._default_moe_home()
    credential = home / "cloud" / "credential.json"
    if not credential.exists():
        return []
    try:
        from moeledger import relayconfig as _relay
        from moeledger.client import EdgeClient
        edge = json.loads((home / "config.json").read_text(encoding="utf-8")).get("cloudEdge")
        token = _relay.credential_token(str(credential))
        if not edge or not token:
            return None
        client = EdgeClient(_relay.check_edge_url(edge), token)
        return sorted(str(d.get("device_id")) for d in client.devices()
                      if d.get("runtime") == "cloud" and not d.get("revoked_at") and d.get("device_id"))
    except Exception:  # noqa: BLE001
        logger.info("claimstore: could not ask the edge which machines there are", exc_info=True)
        return None


def status(store, machines: Optional[List[str]]) -> Dict[str, Any]:
    """Which machines have confirmed the current key."""
    lib = _lib()
    from moeledger import memepoch
    key = store.key
    if key is None:
        return {"ok": False, "error": "no memory key"}
    current = lib.vault.key_fingerprint(key)
    if machines is None:
        return {"ok": False, "current": current, "error": "could not ask the edge which machines there are"}
    store.refresh()
    seen = memepoch.confirmations(store.records(), key)
    return {"ok": True, "current": current,
            "machines": [{"device": m, "confirmed": seen.get(m) == current} for m in machines]}


def complete(store, old_fingerprint: str) -> Dict[str, Any]:
    """The Mac's ``memory/epoch-complete``, sealed under the current key and
    appended to this Mac's chain (the app pushes it with everything else)."""
    from moeledger import memepoch
    lib = _lib()
    fp = (old_fingerprint or "").strip().lower()
    if len(fp) != 64 or any(c not in "0123456789abcdef" for c in fp):
        raise ValueError("a key fingerprint is 64 hex characters")
    if store.key is None:
        raise RuntimeError("no memory key")
    if lib.vault.key_fingerprint(store.key) == fp:
        raise ValueError("that is the current key")
    store.append(lib.records.KIND_DOCUMENT, memepoch.complete_body(fp, store.key), after=store.frontier())
    return {"destroyed": fp}
