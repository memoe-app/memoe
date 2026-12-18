#!/usr/bin/env python3
"""A stand-in for the DevTools endpoint of Moe's browser, for test-confirm-hook.sh.

No browser, no page, no network past loopback. It serves `/json/list` and one
page socket, and answers the three scripts page-facts.py runs by recognising
them, from a scenario file the test rewrites before each call:

  {"url": "https://www.opentable.com/booking/confirm",
   "read": {... what the read script returns ...},
   "list_delay": 0, "draw_count": null, "hidden": false}

Everything it was asked is appended to <scenario>.log, one JSON line per
call, so a test can assert what the page was asked (the labels it was handed,
that the overlay went on and came off, that a picture was taken).

    fake-devtools.py <scenario.json> <port-file>
"""
import base64
import hashlib
import json
import os
import socket
import struct
import sys
import threading
import time

SCENARIO, PORT_FILE = sys.argv[1], sys.argv[2]
# Smallest JPEG worth the name: SOI, a comment, EOI. The card is not drawn here.
JPEG = b"\xff\xd8\xff\xfe\x00\x06fake\xff\xd9"


def scenario():
    try:
        with open(SCENARIO, encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return {}


def log(entry):
    with open(SCENARIO + ".log", "a", encoding="utf-8") as fh:
        fh.write(json.dumps(entry) + "\n")


def recv_frame(conn):
    def read(n):
        buf = b""
        while len(buf) < n:
            chunk = conn.recv(n - len(buf))
            if not chunk:
                raise OSError("closed")
            buf += chunk
        return buf
    b0, b1 = read(2)
    n = b1 & 0x7F
    if n == 126:
        n = struct.unpack(">H", read(2))[0]
    elif n == 127:
        n = struct.unpack(">Q", read(8))[0]
    mask = read(4) if b1 & 0x80 else b"\0\0\0\0"
    data = bytes(b ^ mask[i % 4] for i, b in enumerate(read(n)))
    return b0 & 0x0F, data


def send_frame(conn, text):
    data = text.encode("utf-8")
    n = len(data)
    if n < 126:
        head = bytes([0x81, n])
    elif n < 65536:
        head = bytes([0x81, 126]) + struct.pack(">H", n)
    else:
        head = bytes([0x81, 127]) + struct.pack(">Q", n)
    conn.sendall(head + data)


def answer(method, params):
    sc = scenario()
    if method == "Runtime.evaluate":
        expr = str(params.get("expression") or "")
        if "const CONTROLS" in expr:
            arg = json.loads(expr.rsplit("})(", 1)[1].rstrip().rstrip(")"))
            log({"call": "read", "args": arg})
            time.sleep(float(sc.get("read_delay") or 0))
            read = dict(sc.get("read") or {})
            read.setdefault("url", sc.get("url", ""))
            read.setdefault("hidden", bool(sc.get("hidden")))
            return {"result": {"type": "object", "value": read}}
        if "createElement" in expr:
            arg = json.loads(expr.rsplit("})(", 1)[1].rstrip().rstrip(")"))
            log({"call": "draw", "args": arg})
            want = len(arg.get("secret") or []) + (1 if arg.get("rect") else 0)
            n = sc.get("draw_count")
            return {"result": {"type": "number", "value": want if n is None else n}}
        if "getElementById" in expr and ".remove()" in expr:
            log({"call": "undraw"})
            return {"result": {"type": "boolean", "value": True}}
        log({"call": "evaluate?", "expr": expr[:80]})
        return {"exceptionDetails": {"text": "unknown script"}}
    if method == "Page.captureScreenshot":
        log({"call": "shot", "params": params})
        return {"data": base64.b64encode(JPEG).decode("ascii")}
    log({"call": method})
    return {}


def page_socket(conn, head):
    key = ""
    for line in head.split("\r\n"):
        if line.lower().startswith("sec-websocket-key:"):
            key = line.split(":", 1)[1].strip()
    accept = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
                                           .encode("ascii")).digest()).decode("ascii")
    conn.sendall(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                  "Sec-WebSocket-Accept: %s\r\n\r\n" % accept).encode("ascii"))
    while True:
        op, data = recv_frame(conn)
        if op == 8:
            return
        msg = json.loads(data.decode("utf-8"))
        result = answer(msg.get("method"), msg.get("params") or {})
        if "exceptionDetails" in result:
            out = {"id": msg["id"], "result": {"result": {"type": "undefined"},
                                               "exceptionDetails": result["exceptionDetails"]}}
        elif msg.get("method") == "Runtime.evaluate":
            out = {"id": msg["id"], "result": result}
        else:
            out = {"id": msg["id"], "result": result}
        send_frame(conn, json.dumps(out))


def handle(conn, port):
    try:
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = conn.recv(4096)
            if not chunk:
                return
            head += chunk
        text = head.decode("latin-1")
        path = text.split(" ", 2)[1]
        sc = scenario()
        if path.startswith("/json/list"):
            log({"call": "list"})
            time.sleep(float(sc.get("list_delay") or 0))
            pages = [{"type": "page", "id": "P1", "url": sc.get("url", "https://example.com/"),
                      "title": "t", "webSocketDebuggerUrl": "ws://127.0.0.1:%d/devtools/page/P1" % port}]
            for other in sc.get("others") or []:
                pages.append({"type": "page", "id": other["id"], "url": other["url"], "title": "o",
                              "webSocketDebuggerUrl": "ws://127.0.0.1:%d/devtools/page/%s" % (port, other["id"])})
            body = json.dumps(pages).encode("utf-8")
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s"
                         % (len(body), body))
            return
        if path.startswith("/devtools/page/"):
            log({"call": "attach", "page": path.rsplit("/", 1)[1]})
            page_socket(conn, text)
            return
        conn.sendall(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
    except OSError:
        pass
    finally:
        conn.close()


def main():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(16)
    port = srv.getsockname()[1]
    with open(PORT_FILE + ".tmp", "w") as fh:
        fh.write("%d\n/devtools/browser/fake\n" % port)
    os.replace(PORT_FILE + ".tmp", PORT_FILE)
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=handle, args=(conn, port), daemon=True).start()


if __name__ == "__main__":
    main()
