"""Read one Hermes MCP connection deterministically — no model in the loop.

The one read helper both background passes use: the WATCH monitor script
(hermes-jobs/moe-watch-reader.py, run by Hermes's cron) and the GATHER
crawl (learn.sh's connector sources). Each declares which calls to make;
this makes exactly those calls through Hermes's own MCP client, with
Hermes's cached OAuth token, and returns text that is stable across runs.

Why no model may hold the connection: Hermes has no per-job read-only
allowlist for MCP tools, and its one server-level gate (`trust:
untrusted`) keys on a readOnlyHint annotation that Pulse, for one, does not
set on any tool — so the only way an LLM turn is kept away from a
connection's write tools is for no LLM turn to hold the connection at all.
The reads are DECLARED (a recipe on disk), never chosen by a model, and any
agent turn that later sees the text runs ["memory", "no_mcp"].

Must be run by Hermes's own interpreter (~/.hermes/hermes-agent/.venv), which
is what cron uses for `.py` scripts and what learn.sh's callers use; the
Hermes checkout is put on sys.path here. Import-safe: nothing runs at import.

Python 3.9+, stdlib only besides Hermes itself.
"""

import json
import os
import importlib
import re
import sys
import time
from datetime import datetime, timezone

MAX_CHARS_DEFAULT = 6000


def hermes_home():
    return os.environ.get("HERMES_HOME") or os.path.expanduser("~/.hermes")


def _redact():
    """lib/redact.py, beside this file — the read-time PII backstop."""
    here = os.path.dirname(os.path.abspath(__file__))
    if here not in sys.path:
        sys.path.insert(0, here)
    import redact  # noqa: WPS433
    return redact


def agent_dir():
    """Hermes's checkout: ``HERMES_AGENT_DIR``, ``$HERMES_HOME/hermes-agent``
    (a Mac), ``/opt/hermes`` (the away image, where HERMES_HOME is the
    volume and the checkout is not under it — S6) — the first that holds
    Hermes's MCP client (``tools/mcp/`` since v1.0.0, ``tools/mcp_tool.py``
    before it), else the Mac's default so the import error names it.

    (Looking only for ``tools/mcp_tool.py`` stopped finding v1.0.0 at all,
    which on the away image meant the Mac's path and an ImportError.)"""
    candidates = [os.environ.get("HERMES_AGENT_DIR") or "",
                  os.path.join(hermes_home(), "hermes-agent"), "/opt/hermes"]
    for cand in candidates:
        if cand and any(os.path.isfile(os.path.join(cand, "tools", *rel)) for rel in _CLIENT_FILES):
            return cand
    return candidates[1]


#: What marks a Hermes checkout: its MCP client, in either layout.
_CLIENT_FILES = (("mcp", "__init__.py"), ("mcp_tool.py",))

#: Where each MCP helper this reads lives, newest Hermes first: v1.0.0's
#: tools/mcp/ package, then the tools/mcp_tool_* split before it.
_HOMES = {
    "_load_mcp_config": ("tools.mcp.transport", "tools.mcp_tool_config"),
    "register_mcp_servers": ("tools.mcp.manager", "tools.mcp_tool_discovery"),
    "mcp_prefixed_tool_name": ("tools.mcp.schema", "tools.mcp_tool_schema"),
}
#: The module names `hermes()` hands back for a real Hermes.
_REAL = ("tools.mcp", "tools.mcp_tool")


def hermes():
    """Hermes's MCP client module and tool dispatcher, from the checkout.

    Returned as a pair so callers and tests can hand in a stub."""
    agent = agent_dir()
    if agent not in sys.path:
        sys.path.insert(0, agent)
    try:
        import tools.mcp as mcp_tool  # noqa: WPS433 — v1.0.0's client package
    except ImportError:
        from tools import mcp_tool  # noqa: WPS433
    try:
        from tools.calls import handle_function_call  # noqa: WPS433 — v1.0.0
    except ImportError:
        from model_tools import handle_function_call  # noqa: WPS433
    return mcp_tool, handle_function_call


def _mcp_config(mcp_tool):
    """The configured MCP servers, from wherever this Hermes keeps them.

    `_load_mcp_config` used to live on `tools.mcp_tool` and now lives on
    `tools.mcp_tool_config`; `mcp_tool.__getattr__` raises for anything that
    is not a lazy SDK symbol, so the old spelling is an AttributeError rather
    than a fallback. Measured on the owner's Mac 2026-09-20 at pin
    `ce81ae8305`: every read of every gather source was skipped with
    "module 'tools.mcp_tool' has no attribute '_load_mcp_config'", so the
    learning crawl had been returning nothing at all — silently, because a
    skipped read is reported per tool and an empty gather is not an error.

    v1.0.0 moved it again, to `tools.mcp.transport`. Every home is tried,
    the module handed in first, then newest first. A Hermes with none is a
    real failure and says so, rather than reading as a source with nothing
    in it.
    """
    for module in (None,) + _HOMES["_load_mcp_config"]:
        holder = mcp_tool
        if module:
            try:
                holder = importlib.import_module(module)
            except ImportError:
                continue
        loader = getattr(holder, "_load_mcp_config", None)
        if callable(loader):
            return loader()
    raise RuntimeError(
        "this Hermes exposes no MCP server configuration "
        "(%s._load_mcp_config)" % " / ".join(_HOMES["_load_mcp_config"]))


def _hermes_fn(mcp_tool, name):
    """A Hermes MCP helper from where Hermes keeps it now. Hermes moved
    `register_mcp_servers` to `tools.mcp_tool_discovery` and
    `mcp_prefixed_tool_name` to `tools.mcp_tool_schema`, keeping the old
    `tools.mcp_tool.<name>` only as a shim it said it would remove on
    2026-09-14 (every read printed that warning); v1.0.0 moved both again,
    into `tools.mcp.manager` and `tools.mcp.schema` (`_HOMES`). The real
    module's homes are asked newest first; a stand-in (the tests' stub
    pair) is used as given."""
    if getattr(mcp_tool, "__name__", "") in _REAL:
        for home in _HOMES[name]:
            try:
                fn = getattr(importlib.import_module(home), name, None)
            except ImportError:
                continue
            if fn is not None:
                return fn
    return getattr(mcp_tool, name)


#: The edge's mark for a call that runs on a clock (edge composio_proxy
#: CLOCK_HEADER / SCHEDULED), and the one task here that is a person's own
#: press — Use draft's send — rather than background work.
CLOCK_HEADER = "x-moe-clock"
SCHEDULED = "scheduled"
PERSON_TASKS = frozenset(("moe-offer-send",))
_PROXY_PATH = "/v1/composio/proxy/"


def on_a_clock(cfg, task):
    """``cfg`` with the clock mark added when this is a background read
    through Moe's Composio proxy; ``cfg`` itself otherwise.

    Every read here but a send is background (the situations engine, the
    watches, the learning crawl), and until 2026-12-08 none of them said so:
    the edge counted them as the person asking, they spent the whole
    200-a-day allowance by mid-afternoon, and the person's own question was
    refused. Marked, the edge holds them to a share of the allowance and the
    rest stays the person's. Only the proxy is marked — another server gets
    no header it never asked for — and the configured dict is never changed.
    """
    url = str((cfg or {}).get("url") or "")
    if task in PERSON_TASKS or _PROXY_PATH not in url:
        return cfg
    out = dict(cfg)
    headers = dict(out.get("headers") or {})
    headers[CLOCK_HEADER] = SCHEDULED
    out["headers"] = headers
    return out


# ── a spent allowance stops every background read until it comes back ──────
#
# 2026-12-08: once the edge said the day's background share was used up,
# every background reader kept asking — the situations engine every five
# minutes for each source, the watches on their own clocks — each refused,
# until midnight UTC. The edge's refusal ends in a marker naming when the
# allowance comes back (edge limits.tool_text: `(moe-limit composio:… resets=…`);
# the first reader to meet it writes that instant here, and every background
# read through Moe's Composio proxy is then refused HERE, without a call,
# until it passes. A person's own press (PERSON_TASKS) is never stopped.

SPENT_FILE = "composio-spent.json"
SPENT_DEFAULT_S = 3600.0
_LIMIT = re.compile(r"moe-limit (composio:[a-z_]+) resets=([0-9TZ:+-]+|-)")


def moe_home():
    return os.environ.get("MOE_HOME") or os.path.expanduser("~/.moe")


def spent_path():
    return os.path.join(moe_home(), "feed", SPENT_FILE)


class AllowanceSpent(RuntimeError):
    """A background Composio read not made: the allowance it would spend is
    used up. Its text carries the edge's own marker, so a reader that parks
    on it (lib/situations.py `spent_until`) reads the reset from it."""

    def __init__(self, kind, until):
        self.kind, self.until = kind, until
        stamp = datetime.fromtimestamp(until, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        super().__init__("Not run \u2014 a limit, not a fault: the background allowance is used up "
                         "(moe-limit %s resets=%s)" % (kind, stamp))


def spent_until(now=None):
    """(kind, until) while a recorded spent allowance has not come back, else None."""
    now = time.time() if now is None else now
    try:
        with open(spent_path(), encoding="utf-8") as f:
            doc = json.load(f)
        until = float(doc.get("until") or 0)
    except (OSError, ValueError, TypeError, AttributeError):
        return None
    return (str(doc.get("kind") or "composio:background"), until) if until > now else None


def note_limit(text, now=None):
    """Record the edge's limit marker in ``text``, if it carries one, and
    return the AllowanceSpent to raise; None for any other text."""
    m = _LIMIT.search(text or "")
    if not m:
        return None
    now = time.time() if now is None else now
    until = now + SPENT_DEFAULT_S
    if m.group(2) != "-":
        try:
            until = datetime.strptime(m.group(2), "%Y-%m-%dT%H:%M:%SZ").replace(
                tzinfo=timezone.utc).timestamp()
        except ValueError:
            pass
    path = spent_path()
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"kind": m.group(1), "until": until}, f)
        os.replace(tmp, path)
    except OSError:
        pass
    return AllowanceSpent(m.group(1), until)


def background_proxy(cfg, task):
    """True for a background read through Moe's Composio proxy — the reads
    the edge counts against the background share."""
    return task not in PERSON_TASKS and _PROXY_PATH in str((cfg or {}).get("url") or "")


def connect(connector, mcp_tool, task=None):
    """Bring up ONE server — the one asked for — not every configured one.

    `discover_mcp_tools()` connects everything in config.yaml; here that
    would also wake Vercel and Supabase, which park without an interactive
    OAuth and cost seconds each tick for a connection nobody asked about."""
    servers = _mcp_config(mcp_tool)
    cfg = servers.get(connector)
    if not isinstance(cfg, dict):
        raise RuntimeError("%s is not a configured Hermes MCP server" % connector)
    if background_proxy(cfg, task):
        spent = spent_until()
        if spent:
            raise AllowanceSpent(*spent)
    _hermes_fn(mcp_tool, "register_mcp_servers")(
        {connector: on_a_clock(cfg, task)})


_VOLATILE = re.compile(
    r"^\s*(?:as of|generated|fetched|retrieved|refreshed|updated)\b[^\n]*$", re.I | re.M)

#: The same idea for a JSON answer: a line that is only an execution id.
#: Composio's tool executor returns a `log_id` on every call, so without
#: this two identical reads a day apart differ by one line, the merge sees
#: a change, and a source that has not moved is "learned" again every
#: night. `session_id` goes too, and not only for the noise: an identifier
#: that acts as a capability must never be written into a digest
#: (docs/COMPOSIO.md, fact 5).
_VOLATILE_ID = re.compile(
    r'^\s*"(?:log_id|request_id|execution_id|correlation_id|trace_id|session_id)"\s*:[^\n]*$',
    re.I | re.M)


def stable(text):
    """The result as bytes worth hashing: no 'as of 09:41' lines, no
    execution ids, no trailing whitespace, no runs of blank lines. Content
    dates are kept — a message from Tuesday is content, not noise."""
    text = _VOLATILE_ID.sub("", _VOLATILE.sub("", text or ""))
    text = "\n".join(line.rstrip() for line in text.splitlines())
    return re.sub(r"\n{3,}", "\n\n", text).strip()


def result_text(raw):
    """(text, error). Hermes hands back a JSON string; a tool's own payload
    is usually under `result`, sometimes `content`, an error under `error`."""
    if not isinstance(raw, str):
        raw = str(raw)
    try:
        obj = json.loads(raw)
    except ValueError:
        return raw, ""
    if isinstance(obj, dict):
        if obj.get("error"):
            return "", str(obj["error"])
        for key in ("result", "content", "text"):
            if key in obj:
                val = obj[key]
                return (val if isinstance(val, str) else json.dumps(val, indent=1, sort_keys=True)), ""
        return json.dumps(obj, indent=1, sort_keys=True), ""
    return json.dumps(obj, indent=1, sort_keys=True), ""


def read_connector(connector, reads, max_chars=MAX_CHARS_DEFAULT, hermes_pair=None, task="moe-read"):
    """Make exactly these reads on one connection; return the snapshot text.

    `reads` is a list of {"tool": name, "args": {...}}. Each result is
    normalised (stable) and cut at `max_chars`, under a "## tool args"
    heading, in order. Raises on a failed call — a tool error, an
    unconfigured server — so the caller's failure path runs (for Hermes's
    monitor mode a non-zero exit is a source ERROR, never a change).

    A read may carry `"label"`, and then that is the heading instead of the
    call. It exists for a Composio toolkit, whose reads are dispatched
    through one multiplexer tool: without it every section of a gather
    would be headed COMPOSIO_MULTI_EXECUTE_TOOL and the text handed to the
    understand step would not say what was read."""
    if not re.match(r"^[a-z][a-z0-9_-]{0,31}$", str(connector or "")):
        raise ValueError("bad connector name %r" % (connector,))
    mcp_tool, call = hermes_pair or hermes()
    connect(connector, mcp_tool, task)
    limit = int(max_chars or MAX_CHARS_DEFAULT)
    parts = []
    for read in reads:
        if not isinstance(read, dict) or not str(read.get("tool") or "").strip():
            raise ValueError("a read must name a tool")
        tool = str(read["tool"]).strip()
        args = dict(read.get("args") or {})
        name = _hermes_fn(mcp_tool, "mcp_prefixed_tool_name")(connector, tool)
        raw = call(name, args, task_id="%s-%s" % (task, connector))
        text, err = result_text(raw)
        spent = note_limit(err or text) if task not in PERSON_TASKS else None
        if spent is not None:
            raise spent
        if err:
            raise RuntimeError("%s.%s: %s" % (connector, tool, err))
        # The source's own PII marker, honoured before anything downstream
        # sees the text: neither memory nor a delivery ever gets a field
        # the connection itself says to keep off scheduled surfaces.
        text = stable(_redact().drop_flagged(text))
        if len(text) > limit:
            text = text[:limit].rstrip() + "\n[… cut at %d characters]" % limit
        label = str(read.get("label") or "").strip()
        if not label:
            label = tool if not args else "%s %s" % (tool, json.dumps(args, sort_keys=True))
        parts.append("## %s\n\n%s" % (label, text or "(nothing)"))
    return "\n\n".join(parts) + "\n"


def read_json(connector, read, hermes_pair=None, task="moe-items"):
    """One read, its payload parsed rather than flattened to text — for the
    situations engine's item adapters (lib/composio_items.py), which need a
    message's id, time and sender as fields, not prose.

    The same connection, dispatcher and PII rule as `read_connector`: the
    source's own "keep this off scheduled surfaces" marker is honoured on the
    text before it is parsed. Raises on a tool error. Returns whatever JSON
    the tool gave (dict, list, or a string if it gave no JSON)."""
    if not re.match(r"^[a-z][a-z0-9_-]{0,31}$", str(connector or "")):
        raise ValueError("bad connector name %r" % (connector,))
    mcp_tool, call = hermes_pair or hermes()
    connect(connector, mcp_tool, task)
    if not isinstance(read, dict) or not str(read.get("tool") or "").strip():
        raise ValueError("a read must name a tool")
    name = _hermes_fn(mcp_tool, "mcp_prefixed_tool_name")(
        connector, str(read["tool"]).strip())
    raw = call(name, dict(read.get("args") or {}), task_id="%s-%s" % (task, connector))
    text, err = result_text(raw)
    spent = note_limit(err or text) if task not in PERSON_TASKS else None
    if spent is not None:
        raise spent
    if err:
        raise RuntimeError("%s.%s: %s" % (connector, read["tool"], err))
    text = _redact().drop_flagged(text)
    try:
        return json.loads(text)
    except ValueError:
        return text
