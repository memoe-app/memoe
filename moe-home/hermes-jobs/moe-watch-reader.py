#!/usr/bin/env python3
"""The monitor source for a per-connection WATCH job: read one connection,
deterministically, and print what is there.

Hermes runs this from $HERMES_HOME/scripts/ (cron accepts no other
directory), with its own venv interpreter, no arguments and a sanitised
environment. So: the connection to read comes from MOE_WATCH_CONNECTOR,
which the three-line shim beside this file sets (configure-hermes.py writes
one shim per recipe); the read itself is ~/.moe/lib/mcp_read.py, the one
helper the gather pass shares; and the MCP OAuth token comes from
~/.hermes/mcp-tokens/, a file, which the sanitised environment does not
touch.

What it prints is what Hermes hashes. Same bytes as last time: the agent is
not run and no model is spent. Different bytes: the diff goes in front of an
agent that holds the memory tool and NOTHING else (["memory", "no_mcp"] on
the job) and decides whether a sentence is worth saying. That split is the
whole point — see lib/mcp_read.py for why no model may hold the connection.
The reads are DECLARED in the recipe (~/.moe/watch/<connector>.json — the
person's own file for their own connection, never shipped), never chosen
by a model, and this script makes exactly those calls.

Three gates before anything is read, all printing the one word "disabled" —
the same bytes every tick, so a switched-off watch costs nothing:

  * Settings › Background › "Let Moe get your attention" (`nudges` in
    ~/.moe/config.json) — the answer to "may Moe speak up on its own";
  * Settings › Running in the background › "Learn from … and watch it" (one switch per source since 2026-09-29, over the older "Tell me when something happens here") for this
    connection (`speak` in its learning profile, learn/source_profile.py)
    — the same answer that decides whether the proactive pass may see its
    section of the brief, so one switch silences both ways Moe could bring
    this connection up;
  * `learn/consent.sh check watch:<connector>` — the answer for THIS
    connection, off by default.
"""

import importlib.util
import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime, timezone


def moe_home():
    return os.environ.get("MOE_HOME") or os.path.expanduser("~/.moe")


def _lib():
    """~/.moe/lib/mcp_read.py — the shared read. Imported lazily so the
    gates above run (and "disabled" prints) even if the lib is missing."""
    lib = os.path.join(moe_home(), "lib")
    if lib not in sys.path:
        sys.path.insert(0, lib)
    import mcp_read  # noqa: WPS433
    return mcp_read


def recipe_path(connector):
    # ~/.moe/watch/, not hermes-jobs/: a recipe is one person's own
    # configuration for one of their connections, never product. Nothing
    # under hermes-jobs/ survives an app update that does not ship it, and
    # nothing here is shipped.
    return os.path.join(moe_home(), "watch", "%s.json" % connector)


def load_recipe(connector):
    with open(recipe_path(connector), encoding="utf-8") as f:
        r = json.load(f)
    if not isinstance(r, dict) or r.get("connector") != connector:
        raise ValueError("recipe for %r does not describe %r" % (connector, connector))
    reads = r.get("reads")
    if not isinstance(reads, list) or not reads:
        raise ValueError("recipe for %r declares no reads" % connector)
    for call in reads:
        if not isinstance(call, dict) or not str(call.get("tool") or "").strip():
            raise ValueError("recipe for %r has a read without a tool name" % connector)
        if call.get("args") is not None and not isinstance(call["args"], dict):
            raise ValueError("recipe for %r: args must be an object" % connector)
    return r


# ── gates ────────────────────────────────────────────────────────────────

def nudges_on():
    try:
        with open(os.path.join(moe_home(), "config.json"), encoding="utf-8") as f:
            cfg = json.load(f)
    except (OSError, ValueError):
        return True
    return not (isinstance(cfg, dict) and cfg.get("nudges") is False)


def may_speak(connector):
    """Is "Learn and watch" (its yes, and speak) on for this connection?

    `speak` in its learning profile — resolved from files by
    learn/source_profile.py, imported rather than run: this is a monitor
    and a subprocess per tick is a subprocess nobody sees the cost of.
    A resolver that is missing or will not load is not an answer, and a
    watch the person set up and consented to is not switched off by it."""
    path = os.path.join(moe_home(), "learn", "source_profile.py")
    try:
        spec = importlib.util.spec_from_file_location("moe_source_profile", path)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        prof = mod.resolve("mcp/%s" % connector)
    except Exception:
        return True
    return not (isinstance(prof, dict) and prof.get("speak") is False)


def consented(connector):
    script = os.path.join(moe_home(), "learn", "consent.sh")
    if not os.access(script, os.X_OK):
        # No way to check is a no, never a yes.
        return False
    try:
        return subprocess.run([script, "check", "watch:%s" % connector],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                              timeout=20).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


# ── the read ─────────────────────────────────────────────────────────────

def read_connection(recipe, hermes_pair=None):
    """The watch entry point: the recipe's reads, through lib/mcp_read."""
    lib = _lib()
    return lib.read_connector(recipe["connector"], recipe["reads"],
                              recipe.get("max_chars") or lib.MAX_CHARS_DEFAULT,
                              hermes_pair=hermes_pair, task="moe-watch")


# ── what a watch on Composio spends (2026-12-08) ────────────────────────────
#
# A watch over a connection read through Moe's Composio proxy spends the
# person's daily allowance on every tick, and most ticks find what the last
# one found. So, for those only (another MCP server spends nothing of ours):
#
#   * a read whose answer did not change doubles the wait before the next —
#     10, 20, then 30 minutes — and one that changed is back to every tick;
#   * once the edge has said the background allowance is used up
#     (lib/mcp_read.py `spent_until`), nothing is read until it comes back;
#   * on a Mac, a watch the cloud computer read in the last ten minutes is
#     not read again here — a Mac waking mid-window does not repeat it.
#
# Each of those prints the LAST answer again, byte for byte: Hermes hashes
# what this prints, so the same bytes mean "nothing new" and no agent runs.

QUIET_STEP_S = 300.0
QUIET_MAX_S = 1800.0
PACE_SLACK_S = 60.0
OTHER_SIDE_S = 600.0
JOB_PREFIX = "moe-watch-"
SPENDING = frozenset(("composio",))


def quiet_wait(quiet):
    return 0.0 if quiet <= 0 else min(QUIET_MAX_S, QUIET_STEP_S * (2 ** min(int(quiet), 8)))


def pace_path(connector):
    return os.path.join(moe_home(), "watch", "%s.pace.json" % connector)


def load_pace(connector):
    try:
        with open(pace_path(connector), encoding="utf-8") as f:
            doc = json.load(f)
        return doc if isinstance(doc, dict) else {}
    except (OSError, ValueError):
        return {}


def save_pace(connector, doc):
    path = pace_path(connector)
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(doc, f)
        os.replace(tmp, path)
    except OSError:
        pass


def on_mac():
    return (os.environ.get("MOE_RUNS_IN") or ("mac" if sys.platform == "darwin" else "cloud")) == "mac"


def other_side_read(connector, now):
    """On a Mac: the cloud computer ran this watch within OTHER_SIDE_S
    (``cloud/ran-seen.json``, which the app pulls on wake)."""
    try:
        with open(os.path.join(moe_home(), "cloud", "ran-seen.json"), encoding="utf-8") as f:
            rows = json.load(f).get("ran")
    except (OSError, ValueError, AttributeError):
        return False
    for row in rows if isinstance(rows, list) else []:
        if not isinstance(row, dict) or row.get("job") != JOB_PREFIX + connector \
                or row.get("runtime") == "mac":
            continue
        try:
            at = datetime.strptime(str(row.get("at"))[:19], "%Y-%m-%dT%H:%M:%S").replace(
                tzinfo=timezone.utc).timestamp()
        except ValueError:
            continue
        if 0 <= now - at < OTHER_SIDE_S:
            return True
    return False


def held_back(connector, lib, pace, now):
    """Why this tick reads nothing and repeats the last answer, or None."""
    if not isinstance(pace.get("out"), str):
        return None                       # nothing to repeat: read
    if lib.spent_until(now):
        return "allowance"
    quiet = int(pace.get("quiet") or 0)
    if quiet and now - float(pace.get("read") or 0) < quiet_wait(quiet) - PACE_SLACK_S:
        return "quiet"
    if on_mac() and other_side_read(connector, now):
        return "other-side"
    return None


def main():
    connector = (os.environ.get("MOE_WATCH_CONNECTOR") or (sys.argv[1] if len(sys.argv) > 1 else "")).strip()
    if not re.match(r"^[a-z][a-z0-9_-]{0,31}$", connector):
        print("moe-watch: no connection named (MOE_WATCH_CONNECTOR)", file=sys.stderr)
        return 2
    if not nudges_on() or not may_speak(connector) or not consented(connector):
        print("disabled")
        return 0
    try:
        recipe = load_recipe(connector)
    except (OSError, ValueError) as e:
        print("moe-watch: %s" % e, file=sys.stderr)
        return 1
    spends = str(recipe.get("connector") or connector) in SPENDING
    if not spends:
        try:
            sys.stdout.write(read_connection(recipe))
        except Exception as e:  # a failed read is an error, never a change
            print("moe-watch: %s" % e, file=sys.stderr)
            return 1
        return 0
    now = time.time()
    lib = _lib()
    pace = load_pace(connector)
    if held_back(connector, lib, pace, now):
        sys.stdout.write(pace["out"])
        return 0
    try:
        out = read_connection(recipe)
    except Exception as e:  # a failed read is an error, never a change
        if isinstance(pace.get("out"), str) and isinstance(e, getattr(lib, "AllowanceSpent", ())):
            sys.stdout.write(pace["out"])
            return 0
        print("moe-watch: %s" % e, file=sys.stderr)
        return 1
    quiet = 0 if out != pace.get("out") else int(pace.get("quiet") or 0) + 1
    save_pace(connector, {"out": out, "quiet": quiet, "read": now})
    sys.stdout.write(out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
