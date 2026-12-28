"""`connect_service`: the person asks to connect a service, Moe hands them the
sign-in link (docs/SETTINGS-ASSISTANT.md).

It runs composio.py's own `connect` — what the Connect button runs, so a
duplicate is not minted and stale pending sign-ins are freed — only on the
person's own turn, and every outcome is a sentence. Refusals assert the side
effect: the script never ran.
"""

import importlib.util
import json
import os
import shutil
import sys
import tempfile
import time
import types
import unittest

_PKG = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
_spec = importlib.util.spec_from_file_location(
    "connect_serviceors_connect_under_test", os.path.join(_PKG, "__init__.py"))
plugin = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(plugin)

#: Records its argv beside itself and answers as composio.py does.
FAKE = r'''
import json, os, sys
with open(os.path.join(os.path.dirname(__file__), "argv.json"), "w") as f:
    json.dump(sys.argv[1:], f)
slug = sys.argv[2]
if slug == "gmail":
    print("already connected")
elif slug == "notion":
    print("https://connect.composio.dev/link/abc123")
else:
    print("Composio could not start a sign-in for %s: unknown toolkit" % slug, file=sys.stderr)
    sys.exit(1)
'''


class Ctx:
    def __init__(self):
        self.tools = {}

    def register_hook(self, *_a, **_kw):
        pass

    def register_tool(self, name, toolset, schema, handler, check_fn=None, description="", emoji="", **kw):
        self.tools[name] = {"toolset": toolset, "schema": schema, "handler": handler}


class Case(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.moe = os.path.join(self.dir, "moe")
        os.makedirs(os.path.join(self.moe, "connectors"))
        self.saved = {k: os.environ.get(k) for k in ("MOE_HOME", "HERMES_HOME", "MOE_RUNS_IN")}
        os.environ["MOE_HOME"] = self.moe
        os.environ["HERMES_HOME"] = os.path.join(self.dir, "hermes")
        os.environ.pop("MOE_RUNS_IN", None)
        self.saved_tools = {k: sys.modules.get(k) for k in ("tools", "tools.browser_chrome_extension")}

    def tearDown(self):
        for k, v in self.saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        for k, v in self.saved_tools.items():
            if v is None:
                sys.modules.pop(k, None)
            else:
                sys.modules[k] = v
        shutil.rmtree(self.dir, ignore_errors=True)

    def presence(self, verdict, here=False):
        fake = types.ModuleType("tools.browser_chrome_extension")
        fake.turn_presence = lambda: verdict
        fake.at_this_mac = lambda presence=None: (here, "said by the test")
        sys.modules["tools"] = sys.modules.get("tools") or types.ModuleType("tools")
        sys.modules["tools.browser_chrome_extension"] = fake

    def script(self):
        with open(os.path.join(self.moe, "connectors", "composio.py"), "w") as f:
            f.write(FAKE)

    def argv(self):
        path = os.path.join(self.moe, "connectors", "argv.json")
        return json.load(open(path)) if os.path.exists(path) else None

    def call(self, **args):
        return json.loads(plugin.connect_handler(args))


class Connect(Case):
    def test_a_link_for_what_the_person_asked_for(self):
        self.presence({"live": True, "why": "the person's own turn"})
        self.script()
        out = self.call(service="Notion")
        self.assertTrue(out["success"])
        self.assertEqual(out["result"]["link"], "https://connect.composio.dev/link/abc123")
        self.assertEqual(self.argv(), ["connect", "notion"])

    def test_from_a_phone_chat_too(self):
        self.presence({"live": True, "why": "the person's message"})
        self.script()
        self.assertTrue(self.call(service="notion")["success"])

    def test_already_connected_is_said_not_minted_again(self):
        self.presence({"live": True, "why": "the person's own turn"})
        self.script()
        out = self.call(service="email")
        self.assertTrue(out["success"] and out["result"]["connected"])
        self.assertEqual(self.argv(), ["connect", "gmail"])

    def test_a_second_account_only_when_asked(self):
        self.presence({"live": True, "why": "the person's own turn"})
        self.script()
        self.call(service="gmail", another_account=True)
        self.assertEqual(self.argv(), ["connect", "gmail", "--another"])
        self.call(service="gmail", another_account="yes")
        self.assertEqual(self.argv(), ["connect", "gmail"])

    def test_names_people_use(self):
        self.assertEqual(plugin.connect_slug("Google Calendar"), "googlecalendar")
        self.assertEqual(plugin.connect_slug("google  drive"), "googledrive")
        self.assertEqual(plugin.connect_slug("GitHub"), "github")
        self.assertEqual(plugin.connect_slug("x"), "twitter")

    def test_composios_reason_is_passed_on(self):
        self.presence({"live": True, "why": "the person's own turn"})
        self.script()
        out = self.call(service="frobnitz")
        self.assertFalse(out["success"])
        self.assertIn("unknown toolkit", out["error"])
        self.assertIn("Connections", out["error"])

    def test_nobodys_turn_starts_nothing(self):
        for verdict in ({"live": False, "why": "a scheduled job"}, {}, None):
            self.presence(verdict)
            self.script()
            out = self.call(service="notion")
            self.assertFalse(out["success"])
            self.assertEqual(out["status"], "refused")
            self.assertIsNone(self.argv(), verdict)

    def test_no_script_says_where_to_go(self):
        self.presence({"live": True, "why": "the person's own turn"})
        out = self.call(service="notion")
        self.assertEqual(out["status"], "unavailable")


#: connect.sh, as `--open composio/<slug>` runs it: records its argv, then the
#: lines the real one prints, then stays (the real one waits for the sign-in).
CONNECT_SH = r'''#!/bin/bash
printf '%s\n' "$@" > "$(dirname "$0")/argv"
case "$2" in
  composio/gmail) echo "✓ gmail is already connected"; exit 0 ;;
  composio/broken) echo "✗ Composio could not start a sign-in for broken: no"; exit 1 ;;
esac
echo "SIGN_IN_URL=https://connect.composio.dev/link/abc123"
echo "Opened your browser to sign in."
sleep 2
echo done > "$(dirname "$0")/finished"
'''

CATALOG = {"toolkits": [
    {"slug": "notion", "label": "Notion", "description": "Notes, docs and wikis for teams.", "managed_auth": True},
    {"slug": "clover", "label": "Clover", "description": "Point of sale with notifications.", "managed_auth": False},
    {"slug": "fomo", "label": "Fomo", "description": "Shows Notion pages as social proof.", "managed_auth": False},
    {"slug": "quickbooks", "label": "QuickBooks", "description": "Accounting: invoices and bills.", "managed_auth": True},
    {"slug": "tinybooks", "label": "Tinybooks", "description": "Invoice maker.", "managed_auth": False},
    {"slug": "todoist", "label": "Todoist", "description": "A to do list.", "managed_auth": True},
    {"slug": "googlecalendar", "label": "Google Calendar", "description": "Calendars.", "managed_auth": True},
    {"slug": "googletasks", "label": "Google Tasks", "description": "Tasks beside Google Calendar.", "managed_auth": True},
    {"slug": "hackernews", "label": "Hacker News", "description": "News.", "managed_auth": False, "no_auth": True},
]}
RANKING = {"toolkits": {"quickbooks": {"score": 80}, "tinybooks": {"score": 10}, "notion": {"score": 90}}}


class AtTheMac(Case):
    def setUp(self):
        super().setUp()
        self.presence({"live": True, "why": "the person's own turn", "surface": "local"}, here=True)
        self.script()
        os.makedirs(os.path.join(self.moe, "scripts"))
        self.sh = os.path.join(self.moe, "scripts", "connect.sh")
        with open(self.sh, "w") as f:
            f.write(CONNECT_SH)
        os.chmod(self.sh, 0o755)
        self.catalog()
        self.asked = []
        plugin._twin_cache.clear()
        self.saved_settings = plugin._screen_settings
        self.answer = {"status": "ok"}
        plugin._screen_settings = lambda: types.SimpleNamespace(
            ask_app=lambda request: self.asked.append(request) or self.answer)

    def tearDown(self):
        plugin._screen_settings = self.saved_settings
        super().tearDown()

    def catalog(self):
        for name, blob in (("composio-catalog.json", CATALOG), ("composio-ranking.json", RANKING)):
            with open(os.path.join(self.moe, "connectors", name), "w") as f:
                json.dump(blob, f)

    def sh_argv(self):
        path = os.path.join(self.moe, "scripts", "argv")
        return open(path).read().split() if os.path.exists(path) else None

    def test_the_sign_in_page_opens_in_the_browser(self):
        out = self.call(service="Notion")
        self.assertEqual(out["result"]["opened"], "browser")
        self.assertEqual(self.sh_argv(), ["--open", "composio/notion"])
        self.assertIsNone(self.argv(), "a second link was minted beside the one that opened")

    def test_the_script_outlives_the_call_to_notice_the_sign_in(self):
        began = time.monotonic()
        self.call(service="notion")
        self.assertLess(time.monotonic() - began, 1.8, "the turn waited for the sign-in")
        finished = os.path.join(self.moe, "scripts", "finished")
        self.assertFalse(os.path.exists(finished))
        end = time.monotonic() + 8
        while not os.path.exists(finished) and time.monotonic() < end:
            time.sleep(0.05)
        self.assertTrue(os.path.exists(finished), "the script died with the call")

    def test_already_connected_opens_nothing(self):
        out = self.call(service="email")
        self.assertTrue(out["result"]["connected"])
        self.assertNotIn("opened", out["result"])

    def test_the_reason_it_would_not_start(self):
        out = self.call(service="broken")
        self.assertFalse(out["success"])
        self.assertIn("could not start a sign-in", out["error"])

    def test_a_second_account_is_passed_on(self):
        self.call(service="notion", another_account=True)
        self.assertEqual(self.sh_argv(), ["--open", "composio/notion", "--another"])

    def test_from_a_phone_nothing_opens_on_the_mac(self):
        self.presence({"live": True, "why": "the person's message", "surface": "chat"}, here=False)
        out = self.call(service="notion")
        self.assertEqual(out["result"]["link"], "https://connect.composio.dev/link/abc123")
        self.assertIsNone(self.sh_argv())

    def test_nobodys_turn_opens_nothing(self):
        self.presence({"live": False, "why": "a scheduled job"}, here=True)
        self.assertEqual(self.call(service="notion")["status"], "refused")
        self.assertEqual(self.call(service="tinybooks")["status"], "refused")
        self.assertIsNone(self.sh_argv())
        self.assertEqual(self.asked, [])

    def test_a_key_service_opens_in_connections_and_mints_nothing(self):
        out = self.call(service="Tinybooks")
        self.assertEqual(out["result"]["opened"], "connections")
        self.assertEqual(self.asked, [{"action": "connect", "id": "tinybooks", "value": "Tinybooks"}])
        self.assertIsNone(self.sh_argv())
        self.assertNotEqual((self.argv() or [""])[0], "connect")

    def test_a_key_service_when_the_app_does_not_answer(self):
        self.answer = None
        out = self.call(service="tinybooks")
        self.assertEqual(out["status"], "needs_key")
        self.assertIn("never take the key in the chat", out["error"])

    def test_a_service_with_no_sign_in(self):
        self.assertTrue(self.call(service="hacker news")["result"]["connected"])
        self.assertIsNone(self.sh_argv())


class Find(AtTheMac):
    def find(self, query):
        return json.loads(plugin.find_service_handler({"query": query}))

    def slugs(self, query):
        return [m["service"] for m in self.find(query)["result"]["matches"]]

    def test_a_name_finds_that_service_not_passing_mentions(self):
        self.assertEqual(self.slugs("notion"), ["notion"])
        self.assertEqual(self.slugs("my google calendar"), ["googlecalendar"])
        self.assertEqual(self.slugs("QuickBooks invoices"), ["quickbooks"])

    def test_what_it_is_for_best_known_first(self):
        self.assertEqual(self.slugs("invoicing"), ["quickbooks", "tinybooks"])
        self.assertEqual(self.slugs("todo list"), ["todoist"])

    def test_each_match_says_how_it_connects(self):
        hits = {m["service"]: m for m in self.find("invoice")["result"]["matches"]}
        self.assertEqual(hits["quickbooks"]["connects_by"], "sign_in")
        self.assertEqual(hits["tinybooks"]["connects_by"], "key")

    def test_looking_starts_nothing(self):
        self.find("notion")
        self.assertNotIn("connect", self.argv() or [])
        self.assertIsNone(self.sh_argv())
        self.assertEqual(self.asked, [])

    def test_nothing_fits(self):
        out = self.find("frobnitz")
        self.assertTrue(out["success"])
        self.assertEqual(out["result"]["matches"], [])

    def test_no_catalog_is_said(self):
        os.unlink(os.path.join(self.moe, "connectors", "composio-catalog.json"))
        self.assertEqual(self.find("notion")["status"], "unavailable")

    def test_the_real_catalog(self):
        real = os.path.join(os.path.dirname(os.path.dirname(_PKG)), "connectors")
        for name in ("composio-catalog.json", "composio-ranking.json"):
            shutil.copy(os.path.join(real, name), os.path.join(self.moe, "connectors", name))
        self.assertEqual(self.slugs("quickbooks")[0], "quickbooks")
        self.assertIn("hubspot", self.slugs("crm"))
        self.assertEqual(self.slugs("notion"), ["notion"])


class Registered(Case):
    def test_on_a_mac_only(self):
        ctx = Ctx()
        plugin.register(ctx)
        self.assertIn(plugin.CONNECT_TOOL, ctx.tools)
        self.assertIn(plugin.CONNECT_TOOL, plugin.NOT_CONNECTOR_TOOLS)
        self.assertIn(plugin.FIND_SERVICE_TOOL, ctx.tools)
        os.environ["MOE_RUNS_IN"] = "cloud"
        ctx = Ctx()
        plugin.register(ctx)
        self.assertNotIn(plugin.CONNECT_TOOL, ctx.tools)
        self.assertNotIn(plugin.FIND_SERVICE_TOOL, ctx.tools)


if __name__ == "__main__":
    unittest.main()
