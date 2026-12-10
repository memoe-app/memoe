"""lib/mcp_read marks background reads through Moe's Composio proxy as on a
clock, so the edge holds them to a share of the allowance.

2026-12-08: the situations engine read Gmail, GitHub and Calendar every few
minutes without the mark, the edge counted every read as the person asking,
the 200-a-day allowance was gone by mid-afternoon, and the person's own
"check my trip mail" was refused.
"""
import importlib.util
import os
import shutil
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
LIB = os.path.join(HERE, "..", "..", "lib")

spec = importlib.util.spec_from_file_location("mcp_read", os.path.join(LIB, "mcp_read.py"))
mcp_read = importlib.util.module_from_spec(spec)
sys.path.insert(0, LIB)
spec.loader.exec_module(mcp_read)

PROXY = "https://edge.example/v1/composio/proxy/tool_router/trs_x/mcp"


class StubMcp:
    """The two Hermes helpers `connect` uses, recording what was registered."""

    __name__ = "stub"

    def __init__(self, servers):
        self.servers = servers
        self.registered = None

    def _load_mcp_config(self):
        return self.servers

    def register_mcp_servers(self, servers):
        self.registered = servers


def registered_headers(servers, connector, task):
    stub = StubMcp(servers)
    mcp_read.connect(connector, stub, task)
    return stub.registered[connector].get("headers") or {}


class OnAClock(unittest.TestCase):
    # A scratch MOE_HOME: `connect` parks on a spent allowance it reads from
    # <home>/feed, and without this it read the owner's own — so the suite
    # went red on 2026-12-09, a day his background allowance ran out.
    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="mcp-read-clock.")
        self.saved = os.environ.get("MOE_HOME")
        os.environ["MOE_HOME"] = self.home

    def tearDown(self):
        if self.saved is None:
            os.environ.pop("MOE_HOME", None)
        else:
            os.environ["MOE_HOME"] = self.saved
        shutil.rmtree(self.home, ignore_errors=True)

    def test_a_background_read_through_the_proxy_is_marked(self):
        cfg = {"url": PROXY, "headers": {"x-api-key": "${COMPOSIO_API_KEY}"}}
        for task in ("moe-items", "moe-read", "moe-watch"):
            headers = registered_headers({"composio": cfg}, "composio", task)
            self.assertEqual(headers.get("x-moe-clock"), "scheduled", task)
            self.assertEqual(headers.get("x-api-key"), "${COMPOSIO_API_KEY}")
        # The configured dict is never changed.
        self.assertNotIn("x-moe-clock", cfg["headers"])

    def test_the_persons_send_is_not_marked(self):
        cfg = {"url": PROXY, "headers": {"x-api-key": "k"}}
        headers = registered_headers({"composio": cfg}, "composio", "moe-offer-send")
        self.assertNotIn("x-moe-clock", headers)

    def test_another_server_gets_no_header_it_never_asked_for(self):
        cfg = {"url": "https://mcp.github.example/mcp", "headers": {"Authorization": "x"}}
        headers = registered_headers({"github": cfg}, "github", "moe-items")
        self.assertEqual(headers, {"Authorization": "x"})

    def test_read_json_passes_its_task_through(self):
        """The mark has to reach the registration from the real entry point,
        not only from `connect` called by hand."""
        cfg = {"url": PROXY, "headers": {}}
        stub = StubMcp({"composio": cfg})

        def call(name, args, task_id=None):
            return '{"ok": true}'

        stub.mcp_prefixed_tool_name = lambda server, tool: "mcp__%s__%s" % (server, tool)
        mcp_read.read_json("composio", {"tool": "GMAIL_FETCH_EMAILS", "args": {}},
                           hermes_pair=(stub, call))
        self.assertEqual(stub.registered["composio"]["headers"].get("x-moe-clock"), "scheduled")


if __name__ == "__main__":
    unittest.main()
