"""Loads the playground and checks that DuckDB returns 42, and that scaupdb explains an error.

Needs Google Chrome. Serves site/ itself.
"""
import base64
import hashlib
import http.server
import json
import os
import socket
import struct
import subprocess
import sys
import threading
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SITE = ROOT / "site/dist"
CHROME = os.environ.get(
    "CHROME",
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
)


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


class Quiet(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(SITE), **kwargs)

    def log_message(self, format, *args):
        return


class WS:
    def __init__(self, url):
        rest = url[5:]
        hostport, path = rest.split("/", 1)
        host, port = hostport.split(":")
        self.sock = socket.create_connection((host, int(port)), timeout=30)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall(
            (
                f"GET /{path} HTTP/1.1\r\nHost: {hostport}\r\nUpgrade: websocket\r\n"
                f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
                "Sec-WebSocket-Version: 13\r\n\r\n"
            ).encode()
        )
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise RuntimeError("websocket handshake failed")
            buf += chunk
        expect = base64.b64encode(
            hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
        )
        if expect not in buf:
            raise RuntimeError("bad websocket handshake")
        self.sock.settimeout(60)

    def send(self, payload):
        data = payload.encode()
        header = bytearray([0x81])
        n = len(data)
        if n < 126:
            header.append(0x80 | n)
        elif n < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", n))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", n))
        mask = os.urandom(4)
        header.extend(mask)
        self.sock.sendall(header + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

    def recv(self):
        def readn(n):
            buf = b""
            while len(buf) < n:
                chunk = self.sock.recv(n - len(buf))
                if not chunk:
                    raise RuntimeError("socket closed")
                buf += chunk
            return buf

        while True:
            hdr = readn(2)
            opcode = hdr[0] & 0x0F
            ln = hdr[1] & 0x7F
            if ln == 126:
                ln = struct.unpack("!H", readn(2))[0]
            elif ln == 127:
                ln = struct.unpack("!Q", readn(8))[0]
            data = readn(ln)
            if opcode == 0x8:
                raise RuntimeError("websocket closed")
            if opcode in (0x1, 0x2):
                return data.decode()


class CDP:
    def __init__(self, ws):
        self.ws = ws
        self.n = 0

    def call(self, method, **params):
        self.n += 1
        msg_id = self.n
        self.ws.send(json.dumps({"id": msg_id, "method": method, "params": params}))
        while True:
            msg = json.loads(self.ws.recv())
            if msg.get("id") == msg_id:
                if "error" in msg:
                    raise RuntimeError(msg["error"])
                return msg.get("result", {})

    def eval(self, expression):
        result = self.call("Runtime.evaluate", expression=expression, returnByValue=True)
        if result.get("exceptionDetails"):
            raise RuntimeError(result["exceptionDetails"])
        return result.get("result", {}).get("value")


def main():
    if not Path(CHROME).exists():
        print("Chrome is missing", file=sys.stderr)
        return 1
    subprocess.run(["npm", "--prefix", str(ROOT / "site"), "run", "build"], check=True, stdout=subprocess.DEVNULL)
    http_port = free_port()
    debug_port = free_port()
    server = http.server.ThreadingHTTPServer(("127.0.0.1", http_port), Quiet)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    chrome = subprocess.Popen(
        [
            CHROME,
            "--headless=new",
            "--disable-gpu",
            "--no-first-run",
            f"--remote-debugging-port={debug_port}",
            f"--user-data-dir=/tmp/scaupdb-browser-{debug_port}",
            "about:blank",
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    try:
        pages = None
        deadline = time.time() + 20
        while time.time() < deadline:
            try:
                pages = json.load(urllib.request.urlopen(f"http://127.0.0.1:{debug_port}/json/list"))
                break
            except Exception:
                time.sleep(0.2)
        if not pages:
            print("Chrome did not start", file=sys.stderr)
            return 1
        page = next(item for item in pages if item.get("type") == "page")
        cdp = CDP(WS(page["webSocketDebuggerUrl"]))
        cdp.call("Runtime.enable")
        cdp.call("Page.enable")
        cdp.call("Page.navigate", url=f"http://127.0.0.1:{http_port}/play/")
        status = ""
        deadline = time.time() + 45
        while time.time() < deadline:
            status = cdp.eval("document.querySelector('#status') && document.querySelector('#status').textContent") or ""
            if "ready" in status.lower() or "failed" in status.lower():
                break
            time.sleep(0.3)
        if "ready" not in status.lower():
            print(status, cdp.eval("document.querySelector('#out') && document.querySelector('#out').innerText"), file=sys.stderr)
            return 1
        cdp.eval("document.querySelector('#run').click()")
        text = ""
        deadline = time.time() + 15
        while time.time() < deadline:
            text = cdp.eval("document.querySelector('#out') && document.querySelector('#out').innerText") or ""
            if "42" in text:
                print(text)
                break
            time.sleep(0.2)
        else:
            print(text or "no result", file=sys.stderr)
            return 1
        # The browser has 32 bits, so sizes above them must not wrap around.
        wide = (
            "FROM (VALUES (1), (2)) t(n) SELECT left(\\'Zürich\\', 5000000000) AS a, right(\\'Bern\\', -4294967297) AS b, "
            "regexp_replace(\\'aab\\', \\'a+\\', \\'x\\') AS c, nth_value(n, 4294967297) OVER () AS d, "
            "median(n) OVER () AS e, random() < 1 AND now() IS NOT NULL AS f LIMIT 1"
        )
        cdp.eval(f"document.querySelector('#sql').value = '{wide}'; document.querySelector('#run').click()")
        deadline = time.time() + 15
        while time.time() < deadline:
            text = cdp.eval("document.querySelector('#out') && document.querySelector('#out').innerText") or ""
            if "Zürich" in text and "1.5" in text and "xb" in text:
                print(text)
                break
            time.sleep(0.2)
        else:
            print(text or "no result", file=sys.stderr)
            return 1
        cdp.eval("document.querySelector('#sql').value = 'SELECT city, sum(sold)\\nFROM sale\\nGROUP BY city'; document.querySelector('#run').click()")
        deadline = time.time() + 15
        while time.time() < deadline:
            text = cdp.eval("document.querySelector('#out') && document.querySelector('#out').innerText") or ""
            if "LINE 2: FROM sale" in text and "^^^^" in text and "Did you mean sales?" in text:
                print(text)
                if len(sys.argv) > 1:
                    shot = cdp.call("Page.captureScreenshot", captureBeyondViewport=True)
                    Path(sys.argv[1]).write_bytes(base64.b64decode((shot.get("result") or shot)["data"]))
                return 0
            time.sleep(0.2)
        print(text or "no result", file=sys.stderr)
        return 1
    finally:
        chrome.terminate()
        server.shutdown()


if __name__ == "__main__":
    raise SystemExit(main())
