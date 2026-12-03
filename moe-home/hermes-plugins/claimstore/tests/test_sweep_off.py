"""The end-of-conversation sweep is off, on both sides of the call.

`sweep.py` and claimstore are loaded separately, and `_sweep_module()` keeps
the copy it loaded first. So either can be older than the other: each has to
be off by itself.
"""

import importlib.util
import sys
import types

import pytest


class Untouchable(list):
    """A conversation that must not be read."""

    def _no(self, *a, **k):
        raise AssertionError("the conversation was read")

    __iter__ = __len__ = __bool__ = __getitem__ = __eq__ = __contains__ = __repr__ = _no


CONVO = [{"role": "user", "content": "I'll ring the lease office on Friday about the boiler"},
         {"role": "assistant", "content": "Noted."},
         {"role": "user", "content": "and I still owe Dana an answer about the van"}]


@pytest.fixture
def old_sweep(monkeypatch):
    """An older sweep module, already loaded the way `_sweep_module` keeps it."""
    seen = []
    pkg = types.ModuleType("moe_screen_for_sweep")
    pkg.__path__ = []
    mod = types.ModuleType("moe_screen_for_sweep.sweep")
    mod.sweep = lambda messages, *a, **k: seen.append(list(messages)) or ["opened"]
    monkeypatch.setitem(sys.modules, "moe_screen_for_sweep", pkg)
    monkeypatch.setitem(sys.modules, "moe_screen_for_sweep.sweep", mod)
    return seen


def old_sweep_loops(messages):
    """What claimstore's `_sweep_loops` did before: the other half of the pair."""
    import claimstore
    claimstore._sweep_module().sweep(messages)


def test_the_control_an_older_claimstore_reaches_an_older_sweep(old_sweep):
    old_sweep_loops(CONVO)
    assert old_sweep == [CONVO]


def test_a_new_claimstore_never_calls_an_older_sweep(provider, old_sweep):
    provider.on_session_end(CONVO)
    provider._sweep_loops(CONVO)
    assert old_sweep == []


def test_the_conversation_is_not_read_and_the_files_are_still_written(provider, old_sweep, monkeypatch):
    import claimstore
    wrote = []
    monkeypatch.setattr(provider, "_project", lambda why: wrote.append(("project", why)))
    monkeypatch.setattr(provider, "_write_documents", lambda why: wrote.append(("documents", why)))
    monkeypatch.setattr(claimstore, "_sweep_module",
                        lambda: pytest.fail("sweep.py was loaded at the end of a conversation"))
    provider.on_session_end(Untouchable())
    assert wrote == [("project", "session-end"), ("documents", "session-end")]
    assert provider._sweep_loops(Untouchable()) is None
    assert old_sweep == []


def test_a_reloaded_claimstore_is_off_too(old_sweep):
    import claimstore
    spec = importlib.util.spec_from_file_location(
        "claimstore_again", claimstore.__file__, submodule_search_locations=list(claimstore.__path__))
    again = importlib.util.module_from_spec(spec)
    sys.modules["claimstore_again"] = again
    try:
        spec.loader.exec_module(again)
        p = object.__new__(again.ClaimStoreProvider)
        p._project = p._write_documents = lambda why: None
        p.on_session_end(Untouchable())
        p._sweep_loops(Untouchable())
    finally:
        for name in [n for n in sys.modules if n.split(".")[0] == "claimstore_again"]:
            del sys.modules[name]
    assert old_sweep == []


def test_an_older_claimstore_gets_nothing_from_the_new_sweep(moe_home, monkeypatch):
    for name in ("moe_screen_for_sweep", "moe_screen_for_sweep.sweep", "moe_screen_for_sweep.deliver"):
        monkeypatch.delitem(sys.modules, name, raising=False)
    import claimstore
    mod = claimstore._sweep_module()
    asked = []
    monkeypatch.setattr(mod, "default_call", lambda messages: asked.append(messages) or
                        '[{"slug": "boiler", "what": "ring about the boiler", "kind": "said", "when": "2d"}]')
    before = sorted(p.name for p in moe_home.rglob("*"))
    old_sweep_loops(CONVO)
    old_sweep_loops(Untouchable())
    assert asked == []
    assert sorted(p.name for p in moe_home.rglob("*")) == before
    # Per-turn learning and recall still get their reader from it.
    assert mod.persons_words("Now: today.\n\n" + CONVO[0]["content"]) == CONVO[0]["content"]
