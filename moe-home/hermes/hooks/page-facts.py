#!/usr/bin/env python3
"""What the page says, for the confirmation card: read from Moe's own browser.

The browser gate (confirm-send.sh, `gate_browser`) knows a step MAY pay, send
or delete from the words in the call. It did not know what — the owner,
2026-12-17: "it shows you a pop-up saying 'This might book something, pay for
something…'. It does not show you the details of what exactly it's about to
do — maybe even with a screenshot". So, just before a card goes up, this reads
the page the step acts on and hands back:

  * the control the step presses, by its visible label, found ON THE PAGE
    (from the call's own selector, its label, or the point it clicks), never
    taken from the model's retelling;
  * the facts on the page around it — for a payment the item, when, how
    many, the total and the merchant; for a send who to and the words; for a
    deletion what goes;
  * a picture of the visible page with that control outlined, password and
    card fields blacked out first, written mode 600 under the gate's own
    directory. No picture rather than one with a secret in it.

It is a helper, not a gate. It decides nothing, and every way it can fail —
no browser, a hidden tab, a page that does not answer, a timeout — ends in
`{"ok": false}` and the card the gate would have shown anyway. The caller
bounds it with a hard timeout too.

How it reaches the browser
--------------------------
The same way Hermes does, without asking Hermes: the browser Hermes drives is
Chrome for Testing on a copy of the person's profile under
`$HERMES_HOME/browser-profile/<browser>/`, and Chromium writes the port it
chose to `DevToolsActivePort` there (Hermes's tools/browser_tool_real_profile
reads the same file). A `BROWSER_CDP_URL` the person set wins, as it does for
Hermes. Only a loopback address is ever contacted. Under the hook's tests
(`MOE_HOOK_TEST=1`) only a scratch HERMES_HOME is read, never `~/.hermes`, so
no test can touch the browser of whoever runs it.

Input on stdin, one JSON object:
  {"class": "pay", "site": "opentable.com", "labels": [...], "selectors": [...],
   "points": [[x, y]], "opens": "https://… the call navigates to, or empty",
   "shot": "/abs/path.jpg", "budget": 1.3}
Output on stdout, one JSON object:
  {"ok": true, "headline": "...", "facts": [["Total", "$40.00"], ...],
   "shot": "/abs/path.jpg" | null, "why": "..."}
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import re
import socket
import struct
import sys
import time
import urllib.parse

LOOPBACK = ("127.0.0.1", "localhost", "::1", "[::1]")
OVERLAY_ID = "__moe_confirm_overlay__"
SHOT_TTL = 900.0   # a picture nobody deleted (the hook was killed) goes after this
MAX_SHOT = 12 * 1024 * 1024


class Late(Exception):
    """Out of time. Never retried: the card is waiting."""


class Deadline:
    def __init__(self, seconds):
        self.end = time.monotonic() + max(0.05, float(seconds))

    def left(self):
        rest = self.end - time.monotonic()
        if rest <= 0.01:
            raise Late()
        return rest


# ── finding the browser ──────────────────────────────────────────────────────

def _hermes_home():
    home = os.environ.get("HERMES_HOME") or ""
    real = os.path.realpath(os.path.expanduser("~/.hermes"))
    if os.environ.get("MOE_HOOK_TEST") == "1":
        # A test reads only its own scratch home: never the browser of the
        # person running the suite.
        if not home or os.path.realpath(home) == real:
            return None
        return home
    return home or os.path.expanduser("~/.hermes")


def _loopback(host):
    return (host or "").lower() in LOOPBACK


def _roots():
    """HTTP DevTools roots to try, best first: http://127.0.0.1:<port>."""
    roots = []
    env = (os.environ.get("BROWSER_CDP_URL") or "").strip()
    if env and os.environ.get("MOE_HOOK_TEST") != "1":
        u = urllib.parse.urlparse(env if "://" in env else "http://" + env)
        if _loopback(u.hostname) and u.port:
            roots.append("http://%s:%d" % (u.hostname, u.port))
    home = _hermes_home()
    if home:
        base = os.path.join(home, "browser-profile")
        found = []
        try:
            for entry in os.listdir(base):
                f = os.path.join(base, entry, "DevToolsActivePort")
                try:
                    st = os.stat(f)
                    with open(f, encoding="utf-8-sig") as fh:
                        port = fh.readline().strip()
                except OSError:
                    continue
                if port.isdigit():
                    found.append((st.st_mtime, int(port)))
        except OSError:
            pass
        for _m, port in sorted(found, reverse=True):
            roots.append("http://127.0.0.1:%d" % port)
    return roots


def _http_json(root, path, dl):
    u = urllib.parse.urlparse(root)
    s = socket.create_connection((u.hostname, u.port), timeout=dl.left())
    try:
        s.settimeout(dl.left())
        s.sendall(("GET %s HTTP/1.1\r\nHost: %s:%d\r\nConnection: close\r\n\r\n"
                   % (path, u.hostname, u.port)).encode("ascii"))
        buf = b""
        while True:
            s.settimeout(dl.left())
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
            if len(buf) > 4 * 1024 * 1024:
                break
    finally:
        s.close()
    head, _, body = buf.partition(b"\r\n\r\n")
    if b" 200 " not in head.split(b"\r\n", 1)[0]:
        raise OSError("devtools answered %r" % head[:40])
    if b"chunked" in head.lower():
        out, rest = b"", body
        while rest:
            line, _, rest = rest.partition(b"\r\n")
            n = int(line.strip() or b"0", 16)
            if n == 0:
                break
            out, rest = out + rest[:n], rest[n + 2:]
        body = out
    return json.loads(body.decode("utf-8", "replace"))


def _host(url):
    try:
        return (urllib.parse.urlparse(url).hostname or "").lower()
    except ValueError:
        return ""


def _same_page(url):
    """Host without www, and path without a trailing slash: the page, not
    its query or fragment."""
    try:
        u = urllib.parse.urlparse(str(url or ""))
    except ValueError:
        return ""
    return re.sub(r"^www\.", "", (u.hostname or "").lower()) + (u.path or "/").rstrip("/")


def _pick_page(targets, site):
    """The tab the step acts on: the most recently used page on the site the
    gate named (DevTools lists the most recently active first), else the most
    recent web page at all."""
    pages = [t for t in targets if isinstance(t, dict) and t.get("type") == "page"
             and str(t.get("url") or "").startswith(("http://", "https://"))
             and t.get("webSocketDebuggerUrl")]
    bare = re.sub(r"^www\.", "", (site or "").lower())
    if bare and bare != "this page":
        for t in pages:
            h = re.sub(r"^www\.", "", _host(t.get("url")))
            if h == bare or h.endswith("." + bare) or bare.endswith("." + h):
                return t
    return pages[0] if pages else None


# ── a WebSocket, in the standard library ─────────────────────────────────────
# The hook runs under whatever python3 the Mac has (often 3.9, no packages),
# so no `websockets`. Text frames out, masked; frames in, reassembled.

class Socket:
    def __init__(self, url, dl):
        u = urllib.parse.urlparse(url)
        if u.scheme != "ws" or not _loopback(u.hostname):
            raise OSError("not a loopback DevTools socket")
        self.dl = dl
        self.s = socket.create_connection((u.hostname, u.port or 80), timeout=dl.left())
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        req = ("GET %s HTTP/1.1\r\nHost: %s:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
               "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n"
               % (u.path or "/", u.hostname, u.port or 80, key))
        self.s.sendall(req.encode("ascii"))
        head = b""
        while b"\r\n\r\n" not in head:
            self.s.settimeout(dl.left())
            chunk = self.s.recv(4096)
            if not chunk:
                raise OSError("devtools closed the handshake")
            head += chunk
        head, _, self.buf = head.partition(b"\r\n\r\n")
        if b" 101 " not in head.split(b"\r\n", 1)[0]:
            raise OSError("devtools refused the socket")
        want = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
                                             .encode("ascii")).digest())
        if want.lower() not in head.lower():
            raise OSError("bad handshake")
        self.next_id = 0

    def close(self):
        try:
            self.s.close()
        except OSError:
            pass

    def _read(self, n):
        while len(self.buf) < n:
            self.s.settimeout(self.dl.left())
            chunk = self.s.recv(max(65536, n - len(self.buf)))
            if not chunk:
                raise OSError("devtools closed the socket")
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def _send(self, text, op=1):
        data = text.encode("utf-8")
        head = bytes([0x80 | op])
        n = len(data)
        if n < 126:
            head += bytes([0x80 | n])
        elif n < 65536:
            head += bytes([0x80 | 126]) + struct.pack(">H", n)
        else:
            head += bytes([0x80 | 127]) + struct.pack(">Q", n)
        mask = os.urandom(4)
        body = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
        self.s.settimeout(self.dl.left())
        self.s.sendall(head + mask + body)

    def _message(self):
        parts = []
        while True:
            b0, b1 = self._read(2)
            op, n = b0 & 0x0F, b1 & 0x7F
            if n == 126:
                n = struct.unpack(">H", self._read(2))[0]
            elif n == 127:
                n = struct.unpack(">Q", self._read(8))[0]
            if n > 64 * 1024 * 1024:
                raise OSError("frame too large")
            mask = self._read(4) if b1 & 0x80 else None
            data = self._read(n)
            if mask:
                data = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
            if op == 8:
                raise OSError("devtools closed the socket")
            if op == 9:
                continue
            if op in (0, 1, 2):
                parts.append(data)
                if b0 & 0x80:
                    return b"".join(parts)

    def call(self, method, params=None):
        self.next_id += 1
        mid = self.next_id
        self._send(json.dumps({"id": mid, "method": method, "params": params or {}}))
        while True:
            msg = json.loads(self._message().decode("utf-8", "replace"))
            if msg.get("id") == mid:
                if "error" in msg:
                    raise OSError("%s: %s" % (method, (msg["error"] or {}).get("message")))
                return msg.get("result") or {}

    def evaluate(self, expression, await_promise=False):
        r = self.call("Runtime.evaluate", {"expression": expression, "returnByValue": True,
                                           "awaitPromise": await_promise, "userGesture": False,
                                           "silent": True})
        if r.get("exceptionDetails"):
            raise OSError("page script failed")
        return (r.get("result") or {}).get("value")


# ── what the page says ───────────────────────────────────────────────────────
# One read-only script. It finds the control, reads the text around it, and
# says where any secret field sits so the picture can cover it. It changes
# nothing on the page.

READ_JS = r"""
(function (args) {
  const CONTROLS = 'button, a[href], input[type=submit], input[type=button], input[type=image], ' +
                   '[role=button], [role=link], [role=menuitem], [role=tab], summary';
  const clean = s => String(s || '').replace(/\s+/g, ' ').trim();
  const shown = el => {
    if (!el || !el.getBoundingClientRect) return false;
    const r = el.getBoundingClientRect(), st = getComputedStyle(el);
    return r.width > 1 && r.height > 1 && st.visibility !== 'hidden' && st.display !== 'none' &&
           parseFloat(st.opacity || '1') > 0.05;
  };
  const label = el => clean(el.innerText || el.value || el.getAttribute('aria-label') ||
                            el.getAttribute('title') || el.getAttribute('alt') || '').slice(0, 80);
  const asControl = el => (el && el.closest && el.closest(CONTROLS)) || el;
  let control = null, how = '';
  for (const sel of args.selectors || []) {
    try {
      const el = document.querySelector(sel);
      if (el && shown(el)) { control = asControl(el); how = 'selector'; break; }
    } catch (e) {}
  }
  for (const p of args.points || []) {
    if (control) break;
    const el = document.elementFromPoint(p[0], p[1]);
    if (el && el !== document.body && el !== document.documentElement) { control = asControl(el); how = 'point'; }
  }
  const all = Array.from(document.querySelectorAll(CONTROLS)).filter(shown);
  for (const want of args.labels || []) {
    if (control) break;
    const w = clean(want).toLowerCase();
    if (!w) continue;
    control = all.find(e => label(e).toLowerCase() === w) ||
              all.find(e => { const l = label(e).toLowerCase(); return l && l.length <= 80 && l.includes(w); }) || null;
    if (control) how = 'label';
  }
  if (!control && args.keywords) {
    const rx = new RegExp(args.keywords, 'i');
    const hits = all.filter(e => { const l = label(e); return l && l.length <= 40 && rx.test(l); });
    if (hits.length === 1) { control = hits[0]; how = 'only'; }
  }
  const scopeOf = el => {
    let s = el && el.closest('[role=dialog], [role=alertdialog], dialog, form');
    if (!s && el) {
      s = el.parentElement;
      while (s && s !== document.body && clean(s.innerText).length < 300) s = s.parentElement;
    }
    return s || document.body;
  };
  const scope = scopeOf(control);
  const lines = el => String((el && el.innerText) || '').split('\n').map(clean).filter(Boolean);
  const meta = n => { const m = document.querySelector('meta[property="' + n + '"], meta[name="' + n + '"]');
                      return m ? clean(m.getAttribute('content')).slice(0, 80) : ''; };
  const heading = root => {
    for (const sel of ['h1', '[role=heading][aria-level="1"]', 'h2', 'h3', '[role=heading]']) {
      const h = Array.from((root || document).querySelectorAll(sel)).find(shown);
      if (h && clean(h.innerText)) return clean(h.innerText).slice(0, 120);
    }
    return '';
  };
  const dialog = control && control.closest('[role=dialog], [role=alertdialog], dialog');
  // What is being typed or sent: the fullest editable beside the control.
  let message = '', to = [];
  const fields = Array.from((scope || document).querySelectorAll(
      'textarea, [contenteditable=""], [contenteditable=true], [role=textbox]')).filter(shown);
  for (const f of fields) {
    const v = clean(f.value !== undefined && f.tagName === 'TEXTAREA' ? f.value : f.innerText);
    if (v.length > message.length) message = v;
  }
  for (const f of Array.from(document.querySelectorAll(
      'input[name=to], input[name*=recipient i], [aria-label^="To" i], [aria-label*="recipient" i], ' +
      '[data-hovercard-id], span[email]')).filter(shown).slice(0, 8)) {
    const v = clean(f.getAttribute('email') || f.value || f.innerText || '').slice(0, 80);
    if (v && !/^to$/i.test(v) && !to.includes(v)) to.push(v);
  }
  // Secrets: every field the picture must cover, by where it is on screen.
  const SECRET = /pass(word|code)?|pwd|\bpin\b|card.?(number|num|no)|cc-?(number|csc|exp)|cvv|cvc|csc|security.?code|ssn|iban|routing|account.?number|one-time-code/i;
  const luhn = d => { let t = 0, odd = true; for (let i = d.length - 1; i >= 0; i--) {
                        let x = +d[i]; if (!odd) { x *= 2; if (x > 9) x -= 9; } t += x; odd = !odd; } return t % 10 === 0; };
  const secret = [];
  let secretHidden = 0;
  for (const f of Array.from(document.querySelectorAll('input, textarea, [contenteditable=""], [contenteditable=true]'))) {
    const v = String(f.value !== undefined ? f.value : f.innerText || '');
    const d = v.replace(/[\s-]/g, '');
    const named = [f.type, f.name, f.id, f.autocomplete, f.getAttribute('aria-label'), f.placeholder].join(' ');
    const isSecret = f.type === 'password' || (v && SECRET.test(named)) ||
                     (/^\d{13,19}$/.test(d) && luhn(d));
    if (!isSecret) continue;
    if (shown(f)) { const r = f.getBoundingClientRect(); secret.push([r.left, r.top, r.width, r.height]); }
    else if (v) secretHidden++;
  }
  const PAYFRAME = /stripe|braintree|adyen|checkout\.com|paypal|squareup|square\.|recurly|chargebee|klarna|card|payment|secure|cvc|cvv/i;
  for (const f of Array.from(document.querySelectorAll('iframe'))) {
    const named = [f.src, f.name, f.title, f.id].join(' ');
    if (PAYFRAME.test(named) && shown(f)) { const r = f.getBoundingClientRect(); secret.push([r.left, r.top, r.width, r.height]); }
  }
  const r = control ? control.getBoundingClientRect() : null;
  return {
    url: location.href, title: clean(document.title).slice(0, 120),
    hidden: document.visibilityState === 'hidden',
    control: control ? label(control) : '', how: how,
    rect: r ? [r.left, r.top, r.width, r.height] : null,
    inView: !!(r && r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth),
    scope: lines(scope).slice(0, 120), page: lines(document.body).slice(0, 400),
    heading: heading(dialog || null) || heading(document), dialogHeading: dialog ? heading(dialog) : '',
    site: meta('og:site_name') || meta('application-name'), ogTitle: meta('og:title'),
    message: message.slice(0, 400), to: to.slice(0, 4),
    secret: secret, secretHidden: secretHidden,
    viewport: [innerWidth, innerHeight]
  };
})(__ARGS__)
"""

# The outline and the blackouts, drawn over the page for the picture only and
# taken off straight after it — and taken off by the page itself two seconds
# later if this process is gone before it could (the hook's hard timeout).
DRAW_JS = r"""
(function (a) {
  const old = document.getElementById(a.id); if (old) old.remove();
  const box = document.createElement('div');
  box.id = a.id;
  box.style.cssText = 'position:fixed;inset:0;pointer-events:none;z-index:2147483647;';
  const add = (r, css) => { const d = document.createElement('div');
    d.style.cssText = 'position:fixed;left:' + r[0] + 'px;top:' + r[1] + 'px;width:' + r[2] + 'px;height:' +
                      r[3] + 'px;box-sizing:border-box;' + css; box.appendChild(d); };
  for (const r of a.secret) add(r, 'background:#000;border-radius:3px;');
  if (a.rect) add([a.rect[0] - 5, a.rect[1] - 5, a.rect[2] + 10, a.rect[3] + 10],
                  'border:3px solid #ff9f0a;border-radius:8px;box-shadow:0 0 0 3px rgba(255,255,255,.85),0 0 18px rgba(255,159,10,.7);');
  document.documentElement.appendChild(box);
  setTimeout(() => { const b = document.getElementById(a.id); if (b) b.remove(); }, 2000);
  return new Promise(done => requestAnimationFrame(() => requestAnimationFrame(() => done(box.childElementCount))));
})(__ARGS__)
"""

UNDRAW_JS = "(function(){var b=document.getElementById(%s);if(b){b.remove();}return !document.getElementById(%s);})()"

# ── reading the facts out of the page's lines ────────────────────────────────

MONEY = re.compile(
    r"(?:(?:US|CA|A|NZ|HK|S)?[$€£¥₹₪]\s?\d{1,3}(?:[,\s.]\d{3})*(?:[.,]\d{1,2})?"
    r"|\b\d{1,3}(?:[,.]\d{3})*(?:[.,]\d{1,2})?\s?(?:USD|EUR|GBP|CAD|AUD|ILS|JPY|CHF|NIS)\b)")
TOTAL_LABELS = (
    re.compile(r"(?i)\b(grand\s+total|order\s+total|total\s+(due|price|cost|to\s+pay|charged?)|amount\s+due|"
               r"due\s+(today|now)|you(\x27ll|\s+will)?\s+pay|total)\b"),
    re.compile(r"(?i)\bdeposit\b"),
    re.compile(r"(?i)\b(price|cost|fare|charge)\b"),
)
NOT_TOTAL = re.compile(r"(?i)\b(sub-?total|before\s+tax|per\s+(person|night|month))\b")
WEEKDAY = r"(?:mon|tue|tues|wed|thu|thur|thurs|fri|sat|sun)(?:day|nesday|rsday|urday|sday)?"
MONTH = r"(?:jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*"
DATE = re.compile(
    r"(?i)(\b" + WEEKDAY + r"\b[,.]?\s+)?(\b" + MONTH + r"\.?\s+\d{1,2}(?:st|nd|rd|th)?(?:,?\s+\d{4})?"
    r"|\b\d{1,2}(?:st|nd|rd|th)?\s+" + MONTH + r"\.?(?:,?\s+\d{4})?"
    r"|\b\d{4}-\d{2}-\d{2}\b|\b\d{1,2}/\d{1,2}(?:/\d{2,4})?\b)"
    r"|\b(today|tonight|tomorrow)\b")
TIME = re.compile(r"(?i)\b\d{1,2}:\d{2}\s?(?:[ap]\.?m\.?)?|\b\d{1,2}\s?[ap]\.?m\.?(?![a-z])")
QTY = re.compile(
    r"(?i)\b(?:party\s+of\s+(\d{1,3})|(\d{1,3})\s+(people|persons?|guests?|adults?|children|kids|diners|"
    r"tickets?|seats?|travell?ers?|passengers?|nights?|rooms?|items?|tables?\s+for\s+\d+)|"
    r"(?:qty|quantity)\s*:?\s*(\d{1,3}))\b")

PAY_KEYS = r"\b(pay|book|reserve|purchase|buy|place\s+order|checkout|check\s+out|confirm|subscribe|complete|order)\b"
SEND_KEYS = r"\b(send|post|reply|tweet|publish|submit|comment|share)\b"
DELETE_KEYS = r"\b(delete|remove|cancel|close|deactivate|revoke|erase|unlink|empty)\b"
GRANT_KEYS = r"\b(allow|authori[sz]e|accept|continue|grant|approve)\b"
KEYWORDS = {"pay": PAY_KEYS, "send": SEND_KEYS, "delete": DELETE_KEYS, "grant": GRANT_KEYS}


def _clip(text, n):
    t = re.sub(r"\s+", " ", str(text or "")).strip()
    return t if len(t) <= n else t[: n - 1].rstrip() + "…"


def _with_next(lines):
    """Each line, and each line joined to the next: a label and its amount
    are often two lines of innerText ("Total" / "$40.00")."""
    out = []
    for i, line in enumerate(lines):
        out.append(line)
        if i + 1 < len(lines):
            out.append(line + " " + lines[i + 1])
    return out


def _total(scope, page, control):
    for rx in TOTAL_LABELS:
        for lines in (scope, page):
            for line in _with_next(lines):
                if len(line) > 90 or not rx.search(line) or NOT_TOTAL.search(line):
                    continue
                m = MONEY.search(line[rx.search(line).start():])
                if m:
                    word = rx.search(line).group(0).strip().lower()
                    return m.group(0).strip(), ("Deposit" if "deposit" in word else "Total")
    m = MONEY.search(control or "")
    if m:
        return m.group(0).strip(), "Total"
    return None, None


def _when(scope, page):
    for lines in (scope, page):
        for line in lines:
            if len(line) > 80:
                continue
            d = DATE.search(line)
            if not d:
                continue
            t = TIME.search(line)
            if t:
                return _clip(line, 60)
            # the time is often the next line, or in its own field nearby
            i = lines.index(line)
            for near in lines[i + 1:i + 3]:
                t = TIME.search(near)
                if t and len(near) <= 40:
                    return _clip("%s, %s" % (d.group(0).strip(), t.group(0).strip()), 60)
            return _clip(d.group(0), 40)
    for lines in (scope, page):
        for line in lines:
            t = TIME.search(line)
            if t and len(line) <= 40:
                return _clip(line, 40)
    return None


def _qty(scope, page):
    for lines in (scope, page):
        for line in lines:
            if len(line) > 80:
                continue
            m = QTY.search(line)
            if m:
                if m.group(1):
                    return "%s people" % m.group(1)
                if m.group(4):
                    return m.group(4)
                return _clip(m.group(0), 40)
    return None


def _verb(cls, control):
    c = (control or "").lower()
    if cls == "pay":
        if re.search(r"\b(book|reserve|reservation|booking)\b", c):
            return "Book"
        if re.search(r"\b(subscribe|trial|upgrade|plan)\b", c):
            return "Subscribe to"
        if re.search(r"\b(buy|purchase|order)\b", c):
            return "Buy"
        return "Pay for"
    if cls == "send":
        for w, v in (("tweet", "Post"), ("post", "Post"), ("reply", "Reply"), ("publish", "Publish"),
                     ("comment", "Comment"), ("share", "Share")):
            if w in c:
                return v
        return "Send"
    if cls == "delete":
        for w, v in (("cancel", "Cancel"), ("remove", "Remove"), ("revoke", "Revoke"),
                     ("deactivate", "Deactivate"), ("close", "Close"), ("empty", "Empty")):
            if w in c:
                return v
        return "Delete"
    return ""


def describe(cls, site, read):
    """(headline or None, [(label, value)]) from what the page said."""
    scope = [str(x) for x in (read.get("scope") or [])]
    page = [str(x) for x in (read.get("page") or [])]
    control = _clip(read.get("control"), 50)
    facts = []
    if control:
        facts.append(("Button", "“%s”" % control))
    headline = None
    where = site or _host(read.get("url")) or "this page"
    if cls == "pay":
        total, total_label = _total(scope, page, control)
        when = _when(scope, page)
        qty = _qty(scope, page)
        item = _clip(read.get("dialogHeading") or read.get("heading") or read.get("ogTitle") or "", 60)
        merchant = _clip(read.get("site") or where, 40)
        if item and item.lower() == merchant.lower():
            item = ""
        for label, value in (("What", item), ("When", when), ("How many", qty),
                             (total_label or "Total", total), ("Merchant", merchant)):
            if value:
                facts.append((label, value))
        if item or when or qty or total:
            head = "%s %s" % (_verb(cls, control), item or "something on %s" % where)
            if qty and qty.isdigit():
                head += (" \u00d7 %s" % qty) if qty != "1" else ""
            elif qty:
                head += " for %s" % qty
            if when:
                head += ", %s" % when
            if total:
                head += " — %s%s" % (total, " deposit" if total_label == "Deposit" else "")
            headline = head
    elif cls == "send":
        to = [_clip(t, 60) for t in (read.get("to") or []) if t]
        message = _clip(read.get("message"), 300)
        if to:
            facts.append(("To", ", ".join(to[:3])))
        if message:
            facts.append(("Message", "“%s”" % message))
        facts.append(("Where", where))
        verb = _verb(cls, control)
        if message:
            head = "%s “%s”" % (verb, _clip(message, 70))
            head += (" to %s" % ", ".join(to[:2])) if to else (" on %s" % where)
            headline = head
    elif cls == "delete":
        what = _clip(read.get("dialogHeading") or "", 90)
        if not what:
            for line in scope[:6]:
                if re.search(KEYWORDS["delete"], line, re.I) and 8 <= len(line) <= 100 and line != control:
                    what = _clip(line, 90)
                    break
        if what:
            facts.append(("What", what))
            lead = what if re.match(KEYWORDS["delete"], what, re.I) else "%s %s" % (_verb(cls, control), what)
            headline = "%s on %s" % (_clip(lead, 100), where)
        facts.append(("Where", where))
    elif cls == "grant":
        head = _clip(read.get("heading") or "", 100)
        if head:
            facts.append(("Page says", head))
            m = re.search(r"(?i)^(.{2,50}?)\s+wants\s+(to\s+)?access", head)
            if m:
                headline = "Give %s access to your account on %s" % (m.group(1), where)
        facts.append(("Where", where))
    else:
        head = _clip(read.get("heading") or read.get("title") or "", 80)
        if head:
            facts.append(("Page", head))
        facts.append(("Where", where))
    if read.get("rect") and not read.get("inView"):
        facts.append(("Note", "the button is below what the picture shows"))
    return headline, facts[:7]


# ── the picture ──────────────────────────────────────────────────────────────

def _sweep(directory):
    now = time.time()
    try:
        for name in os.listdir(directory):
            if name.startswith("moe-shot-"):
                p = os.path.join(directory, name)
                try:
                    if now - os.lstat(p).st_mtime > SHOT_TTL:
                        os.remove(p)
                except OSError:
                    pass
    except OSError:
        pass


def _write_private(path, data):
    d = os.path.dirname(path)
    os.makedirs(d, mode=0o700, exist_ok=True)
    try:
        os.chmod(d, 0o700)
    except OSError:
        pass
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
    with os.fdopen(fd, "wb") as fh:
        fh.write(data)


def picture(ws, read, path, dl):
    """The visible page with the control outlined and secrets blacked out,
    or None (and why). Never leaves the overlay behind on a path it controls."""
    if not path:
        return None, "no place to keep it"
    if read.get("hidden"):
        # A hidden tab draws no frame: Chrome would make us wait, and fronting
        # it would take the person's window.
        return None, "the tab is in the background"
    secret = [r for r in (read.get("secret") or []) if isinstance(r, list) and len(r) == 4]
    drawn = False
    try:
        args = {"id": OVERLAY_ID, "secret": secret, "rect": read.get("rect") if read.get("inView") else None}
        n = ws.evaluate(DRAW_JS.replace("__ARGS__", json.dumps(args)), await_promise=True)
        drawn = True
        want = len(secret) + (1 if args["rect"] else 0)
        if not isinstance(n, int) or n != want:
            return None, "could not cover the page's private fields"
        shot = ws.call("Page.captureScreenshot", {"format": "jpeg", "quality": 80, "fromSurface": True})
        data = base64.b64decode(shot.get("data") or "")
        if not data or len(data) > MAX_SHOT:
            return None, "no picture came back"
    finally:
        if drawn:
            try:
                ws.evaluate(UNDRAW_JS % (json.dumps(OVERLAY_ID), json.dumps(OVERLAY_ID)))
            except Exception:
                pass   # the page removes it itself in two seconds
    dl.left()
    _write_private(path, data)
    return path, ""


def read_page(req):
    dl = Deadline(req.get("budget") or 1.3)
    cls = str(req.get("class") or "")
    site = str(req.get("site") or "")
    shot_path = str(req.get("shot") or "")
    if shot_path:
        _sweep(os.path.dirname(shot_path))
    roots = _roots()
    if not roots:
        return {"ok": False, "why": "no browser to read"}
    target = None
    for root in roots[:3]:
        try:
            target = _pick_page(_http_json(root, "/json/list", dl), site)
        except (OSError, ValueError):
            continue
        if target:
            break
    if not target:
        return {"ok": False, "why": "no page open in Moe's browser"}
    opens = str(req.get("opens") or "")
    if opens and _same_page(opens) != _same_page(target.get("url")):
        # The step opens its page itself, so the tab shows the page BEFORE
        # it: reading that would put another page's facts on the card.
        return {"ok": False, "why": "the step opens a different page first"}
    ws = Socket(str(target["webSocketDebuggerUrl"]), dl)
    try:
        args = {"labels": [str(x) for x in (req.get("labels") or [])][:4],
                "selectors": [str(x) for x in (req.get("selectors") or [])][:6],
                "points": [[float(p[0]), float(p[1])] for p in (req.get("points") or [])
                           if isinstance(p, (list, tuple)) and len(p) == 2][:2],
                "keywords": KEYWORDS.get(cls, "")}
        read = ws.evaluate(READ_JS.replace("__ARGS__", json.dumps(args)))
        if not isinstance(read, dict):
            return {"ok": False, "why": "the page did not answer"}
        headline, facts = describe(cls, site, read)
        shot, why_not = None, ""
        try:
            shot, why_not = picture(ws, read, shot_path, dl)
        except Exception:
            # Out of time or a page that would not draw: the facts still
            # stand, the card just has no picture (and none is left behind).
            shot, why_not = None, "the picture failed"
            try:
                os.remove(shot_path)
            except OSError:
                pass
        return {"ok": True, "headline": headline, "facts": facts, "shot": shot,
                "control_found": bool(read.get("control")), "no_shot": why_not}
    finally:
        ws.close()


def main():
    try:
        req = json.loads(sys.stdin.read() or "{}")
        if not isinstance(req, dict):
            raise ValueError
    except ValueError:
        print(json.dumps({"ok": False, "why": "bad request"}))
        return 0
    try:
        out = read_page(req)
    except Late:
        out = {"ok": False, "why": "the page took too long"}
    except Exception as exc:   # every failure is "show the card as it was"
        out = {"ok": False, "why": "could not read the page (%s)" % type(exc).__name__}
    if not out.get("ok") and req.get("shot"):
        try:
            os.remove(str(req["shot"]))
        except OSError:
            pass
    sys.stdout.write(json.dumps(out, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
