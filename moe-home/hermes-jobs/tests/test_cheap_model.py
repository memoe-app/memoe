"""lib/cheap_model.py: every background reader Moe runs on its own uses the
cheapest model the person's CURRENT provider serves (model-tiers.json), and a
provider the table does not know keeps the person's chosen model.

Why it exists (CLAUDE.md, "Moe is not Claude-specific"): Hermes's
``call_llm(task="classify")`` with nothing pinned is served on a non-Claude
brain by the auxiliary auto chain, whose first step is the main provider AND
the main model — so the loop sweep, the situations sensor, the Composio
planner and per-turn learning all ran on the conversation's model, billed per
call on an API key. The providers below are stubs; the table is the real one.

    python3 -m unittest moe-home/hermes-jobs/tests/test_cheap_model.py
"""

import importlib.util
import json
import os
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
MOE_SRC = os.path.abspath(os.path.join(HERE, "..", ".."))
LIB = os.path.join(MOE_SRC, "lib")
TIERS = os.path.join(MOE_SRC, "hermes", "model-tiers.json")


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class Recorder:
    """Hermes's call_llm, recording what each call pinned."""

    def __init__(self, refuse_model=None):
        self.calls = []
        self.refuse_model = refuse_model

    def __call__(self, task=None, **kw):
        self.calls.append(dict(kw, task=task))
        if self.refuse_model and kw.get("model") == self.refuse_model:
            raise ValueError("model not supported on this account")
        return "[]"


class CheapModelTest(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp()
        os.environ["MOE_HOME"] = self.home  # no installed table: the repo's is read
        os.environ.pop("MOE_MODEL_TIERS", None)
        sys.modules.pop("cheap_model", None)
        self.cm = load("cheap_model", os.path.join(LIB, "cheap_model.py"))
        with open(TIERS, encoding="utf-8") as f:
            self.table = json.load(f)["cheapest"]

    def test_each_provider_gets_its_own_cheapest_model(self):
        self.assertGreaterEqual(len(self.table), 5, "the real table, not an invented one")
        for provider, cheap in self.table.items():
            llm = Recorder()
            self.cm.call([{"role": "user", "content": "x"}], 100, 10, llm=llm,
                         provider=provider, model="the-model-they-chose")
            self.assertEqual(llm.calls[0]["provider"], provider)
            self.assertEqual(llm.calls[0]["model"], cheap, provider)
            self.assertEqual(llm.calls[0]["task"], "classify")

    def test_a_provider_the_table_does_not_know_keeps_the_chosen_model(self):
        for provider in ("custom", "lmstudio", "ollama", ""):
            llm = Recorder()
            self.cm.call([{"role": "user", "content": "x"}], 100, 10, llm=llm,
                         provider=provider, model="qwen-local-32b")
            self.assertNotIn("model", llm.calls[0], provider)
            self.assertNotIn("provider", llm.calls[0], provider)

    def test_the_current_brain_is_read_when_nobody_says(self):
        self.cm.current_brain = lambda: ("openai-codex", "the-big-one")
        llm = Recorder()
        self.cm.call([{"role": "user", "content": "x"}], llm=llm)
        self.assertEqual(llm.calls[0]["model"], self.table["openai-codex"])

    def test_a_cheap_model_the_provider_refuses_falls_back_once_to_the_chosen_one(self):
        llm = Recorder(refuse_model=self.table["openrouter"])
        self.cm.call([{"role": "user", "content": "x"}], llm=llm, provider="openrouter", model="big")
        self.assertEqual(len(llm.calls), 2)
        self.assertEqual(llm.calls[1]["provider"], "openrouter")
        self.assertNotIn("model", llm.calls[1])

    def test_the_installed_table_wins_over_the_repo_copy(self):
        os.makedirs(os.path.join(self.home, "hermes"))
        with open(os.path.join(self.home, "hermes", "model-tiers.json"), "w") as f:
            json.dump({"cheapest": {"openai-api": "installed-small"}}, f)
        self.assertEqual(self.cm.route("openai-api", "big"), {"provider": "openai-api",
                                                              "model": "installed-small"})


class Unavailable(RuntimeError):
    pass


Unavailable.__name__ = "AuxiliaryClientUnavailable"


class ThroughTheGatewayTest(unittest.TestCase):
    """2026-12-08: on a Claude plan the brain's credential lives only in the
    gateway's environment, and Hermes runs cron scripts with credentials
    scrubbed — every background model call from a job failed with
    AuxiliaryClientUnavailable (Drive, LinkedIn and Reddit reads, all day).
    The script asks the gateway, which makes the same call itself."""

    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="cm-")
        os.environ["MOE_HOME"] = self.home
        os.environ.pop("MOE_MODEL_TIERS", None)
        sys.modules.pop("cheap_model", None)
        # Two loads of the module: one is the gateway (it serves), one the script.
        self.gateway = load("cheap_model_gateway", os.path.join(LIB, "cheap_model.py"))
        self.script = load("cheap_model_script", os.path.join(LIB, "cheap_model.py"))
        self.sock = os.path.join(self.home, "m.sock")
        self.served = Recorder()
        self.server = self.gateway.serve(self.sock, llm=self.served)
        self.msgs = [{"role": "user", "content": "plan this"}]

    def tearDown(self):
        if self.server is not None:
            self.server.close()

    def unreachable(self, task=None, **kw):
        raise Unavailable("Provider 'claude-code-cli' is set in config.yaml but no credentials "
                          "were found.")

    def test_a_script_that_cannot_reach_the_brain_asks_the_gateway(self):
        self.assertEqual(oct(os.stat(self.sock).st_mode & 0o777), "0o600")
        out = self.script.call(self.msgs, 100, 10, llm=self.unreachable,
                               provider="claude-code-cli", model="m", relay=self.sock)
        self.assertEqual(out, "[]")
        self.assertEqual(len(self.served.calls), 1)
        self.assertEqual(self.served.calls[0]["task"], "classify")
        self.assertEqual(self.served.calls[0]["messages"], self.msgs)

    def test_the_chosen_model_is_relayed_as_the_chosen_model(self):
        self.script.call_chosen(self.msgs, 100, 10, llm=self.unreachable, provider="x",
                                model="y", relay=self.sock)
        self.assertEqual(len(self.served.calls), 1)

    def test_a_brain_the_script_can_reach_never_uses_the_relay(self):
        # An API key in .env, a ChatGPT sign-in in auth.json, a custom endpoint:
        # every provider in the table, and one it does not know.
        for provider in list(self.script.cheapest_models()) + ["custom"]:
            if provider.startswith("claude-code"):
                continue
            llm = Recorder()
            self.script.call(self.msgs, 100, 10, llm=llm, provider=provider, model="chosen",
                             relay=self.sock)
            self.assertEqual(len(llm.calls), 1, provider)
        self.assertEqual(self.served.calls, [], "nothing went through the gateway")

    def test_a_limit_or_an_outage_is_not_relayed(self):
        def outage(task=None, **kw):
            raise TimeoutError("read timed out")
        with self.assertRaises(TimeoutError):
            self.script.call(self.msgs, 100, 10, llm=outage, provider="openrouter", model="m",
                             relay=self.sock)
        self.assertEqual(self.served.calls, [])

    def test_with_no_gateway_the_original_failure_is_raised(self):
        with self.assertRaises(Unavailable):
            self.script.call(self.msgs, 100, 10, llm=self.unreachable, provider="claude-code-cli",
                             model="m", relay=os.path.join(self.home, "absent.sock"))

    def test_the_gateway_never_relays_to_itself(self):
        with self.assertRaises(Unavailable):
            self.gateway.call(self.msgs, 100, 10, llm=self.unreachable, provider="claude-code-cli",
                              model="m", relay=self.sock)

    def test_a_request_that_is_not_a_background_call_is_refused(self):
        self.assertIn("error", self.gateway.answer_request(b'{"kind": "shell", "messages": [1]}',
                                                          llm=self.served))
        self.assertIn("error", self.gateway.answer_request(b"nonsense", llm=self.served))
        self.assertEqual(self.served.calls, [])

    def test_the_gateways_failure_still_reads_as_unreachable_to_the_engine(self):
        def gateway_cannot_either(task=None, **kw):
            raise Unavailable("no credentials were found")
        self.server.close()
        os.unlink(self.sock)
        g = load("cheap_model_gateway2", os.path.join(LIB, "cheap_model.py"))
        self.server = g.serve(self.sock, llm=gateway_cannot_either)
        with self.assertRaises(RuntimeError) as caught:
            self.script.call(self.msgs, 100, 10, llm=self.unreachable,
                             provider="claude-code-cli", model="m", relay=self.sock)
        self.assertIn("AuxiliaryClientUnavailable", str(caught.exception))


class EveryBackgroundReaderUsesIt(unittest.TestCase):
    """The four readers the owner named (2026-09-24), each through its own
    default_call, on a brain that is not Claude."""

    def setUp(self):
        os.environ["MOE_HOME"] = tempfile.mkdtemp()
        sys.modules.pop("cheap_model", None)
        self.cm = load("cheap_model", os.path.join(LIB, "cheap_model.py"))
        sys.modules["cheap_model"] = self.cm
        self.cm.current_brain = lambda: ("openai-codex", "the-big-one")
        self.llm = Recorder()
        real = self.cm.call

        def call(messages, max_tokens=500, timeout=60, **kw):
            return real(messages, max_tokens, timeout, llm=self.llm, **kw)
        self.cm.call = call
        with open(TIERS, encoding="utf-8") as f:
            self.cheap = json.load(f)["cheapest"]["openai-codex"]

    def tearDown(self):
        sys.modules.pop("cheap_model", None)

    def check(self, default_call):
        default_call([{"role": "user", "content": "x"}])
        self.assertEqual(self.llm.calls[-1]["model"], self.cheap)

    def test_situations(self):
        self.check(load("situations_cheap", os.path.join(LIB, "situations.py")).default_call)

    def test_composio_items(self):
        self.check(load("composio_items_cheap", os.path.join(LIB, "composio_items.py")).default_call)

    def test_loop_sweep_and_turn_learning(self):
        plugins = os.path.join(MOE_SRC, "hermes-plugins")
        pkg = type(sys)("moe_screen_cheap")
        pkg.__path__ = [os.path.join(plugins, "moe-screen")]
        sys.modules["moe_screen_cheap"] = pkg
        sweep = load("moe_screen_cheap.sweep", os.path.join(plugins, "moe-screen", "sweep.py"))
        self.check(sweep.default_call)
        learn = load("learn_turn_cheap", os.path.join(plugins, "claimstore", "learn_turn.py"))
        self.check(learn.default_call)


if __name__ == "__main__":
    unittest.main()
