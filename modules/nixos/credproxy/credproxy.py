"""Credential-injecting HTTP proxy, with a one-time page for replacing tokens.

Local programs call http://127.0.0.1:<port>/<route>/<path>; the proxy forwards
to the route's upstream and adds the route's credentials (headers and/or query
parameters). The tokens live in a state directory only this service's user can
read, so the programs using them never hold them.

Routes file (JSON; kept secret by the host config):
  {
    "<route>": {"upstream": "https://host", "headers": {"Name": "Bearer {tok}"},
                "query": {"param": "{tok}"}},
    "_tokens": {"tok": {"seed": {"file": "~/path", "env": "KEY"}}},
    "_intake": {"publicUrl": "https://host.example", "path": "/vault"}
  }
Templates: {tok}, {tok|after_dot}, {tok|before_dot}, {tok|basic:USER}.
Optional per route:
  "port": 9000 — also serve this route alone at the root of its own loopback
     port (for web apps that assume they live at "/", e.g. in a headless browser).
  "wsAuth": {"type": "auth", "access_token": "{tok}"} — WebSocket upgrades are
     tunnelled; the client's first text message whose "type" matches is
     replaced by this one (e.g. an auth handshake), the rest passes as is.
A token missing from the store is restored from --backup (JSON name -> value,
the sops copy of the store), else imported per its seed spec from the --blob
JSON of path -> content: whole file, an env-style KEY, or a JSON "json" field.

Browsers: requests must name a loopback Host. The shared port refuses anything
a web page sends; a route's own port accepts only its own pages.

Token replacement: POST /_intake/new {"name", "for"} on the loopback port gives
a one-time URL; the person opens it and pastes the new value. The page listens
on a Unix socket only root can reach, behind `tailscale serve`, and takes a
value only from a signed-in tailnet user on another device ("_intake": {"users":
[...]} narrows it to those logins). So a local program can ask for a new value
but not supply one. GET /_intake/<id> gives its status. GET /_intake/stats:
per-route request counts and last status, and when each token was last set
(never values). Values are never logged or returned.
"""
import argparse
import base64
import errno
import hashlib
import hmac
import html
import http.client
import json
import os
import re
import secrets
import socket
import socketserver
import ssl
import struct
import sys
import tempfile
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te", "trailers",
       "transfer-encoding", "upgrade", "host", "content-length"}
INTAKE_TTL = 15 * 60
MAX_PENDING = 20
MAX_JSON = 1 << 16
MAX_AUTH_FRAME = 1 << 20
LOOPBACK = {"127.0.0.1", "localhost", "[::1]"}


def load_json(path, default=None):
    try:
        with open(path) as f:
            return json.load(f)
    except FileNotFoundError:
        if default is not None:
            return default
        raise


def write_private(path, data):
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path))  # mode 0600
    with os.fdopen(fd, "w") as f:
        json.dump(data, f)
    os.replace(tmp, path)


def parse_seed(text, spec):
    if "env" in spec:
        for line in text.splitlines():
            line = line.strip()
            if line.startswith("export "):
                line = line[7:]
            k, sep, v = line.partition("=")
            if sep and k.strip() == spec["env"]:
                return v.strip().strip("'\"")
        return None
    if "json" in spec:
        v = json.loads(text)
        for part in spec["json"].split("."):
            v = v[part]
        return str(v)
    return text.strip() or None


# --- seed (runs before the service starts) ---------------------------------

def seed(args):
    routes = load_json(args.routes)
    store_path = os.path.join(args.state, "tokens.json")
    store = load_json(store_path, {})
    backup = {}
    if args.backup and os.path.exists(args.backup):
        try:
            backup = load_json(args.backup)
        except ValueError:
            backup = {}
    blob = {}
    if args.blob and os.path.exists(args.blob):
        blob = load_json(args.blob)
        if isinstance(blob, str):
            blob = json.loads(blob)
    added, missing = 0, []
    for name, t in routes.get("_tokens", {}).items():
        if store.get(name):
            continue
        spec = t.get("seed") or {}
        rel = spec.get("file", "")
        value = backup.get(name) or None
        if not value:
            for key in (rel, "~/" + rel.removeprefix("~/"), rel.removeprefix("~/")):
                if key in blob:
                    value = parse_seed(blob[key], spec)
                    break
        if value:
            store[name] = value
            added += 1
        else:
            missing.append(name)
    write_private(store_path, store)
    meta_path = os.path.join(args.state, "tokens.meta.json")
    meta = load_json(meta_path, {})
    for name in store:
        meta.setdefault(name, {"updated": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "via": "import"})
    write_private(meta_path, meta)
    print(f"credproxy seed: {added} imported, {len(store)} stored, missing: {', '.join(missing) or 'none'}")


# --- serve -----------------------------------------------------------------

class State:
    def __init__(self, routes_path, state_dir, public_port=None):
        self.routes = load_json(routes_path)
        self.public_port = public_port
        self.state_dir = state_dir
        self.store_path = os.path.join(state_dir, "tokens.json")
        self.store = load_json(self.store_path, {})
        self.lock = threading.Lock()
        self.intake_lock = threading.Lock()
        self.intake = {}  # id -> {name, for, t_hash, expires, status}
        self.meta_path = os.path.join(state_dir, "tokens.meta.json")
        self.meta = load_json(self.meta_path, {})
        self.stats = {}  # route -> counters, in memory since start
        self.started = time.time()

    def count(self, route, status):
        # "err" (and lastErrAt, which the dashboard warns on) is 5xx only: the
        # proxy or upstream failing. 4xx is the caller's mistake (a wrong path,
        # a topic the token can't read) and is counted apart.
        r = self.stats.setdefault(route, {"ok": 0, "err": 0, "client": 0, "last": None, "lastAt": None, "lastErrAt": None})
        r["ok" if status < 400 else "client" if status < 500 else "err"] += 1
        r["last"], r["lastAt"] = status, time.time()
        if status >= 500:
            r["lastErrAt"] = time.time()

    def render(self, template, used=None):
        """Fill in the tokens; `used` collects every secret string involved."""
        out, i = [], 0
        while i < len(template):
            j = template.find("{", i)
            if j < 0:
                out.append(template[i:])
                break
            k = template.index("}", j)
            out.append(template[i:j])
            name, _, flt = template[j + 1:k].partition("|")
            v = self.store.get(name)
            if v is None:
                raise KeyError(name)
            parts = [v]
            if flt == "after_dot":
                v = v.split(".", 1)[1]
            elif flt == "before_dot":
                v = v.split(".", 1)[0]
            elif flt.startswith("basic:"):
                v = base64.b64encode(f"{flt[6:]}:{v}".encode()).decode()
            if used is not None:
                used.update(parts + [v])
            out.append(v)
            i = k + 1
        return "".join(out)

    def save_token(self, name, value):
        with self.lock:
            prev_path = os.path.join(self.state_dir, "tokens.prev.json")
            prev = load_json(prev_path, {})
            if name in self.store:
                prev[name] = self.store[name]
                write_private(prev_path, prev)
            self.store[name] = value
            write_private(self.store_path, self.store)
            self.meta[name] = {"updated": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "via": "page"}
            write_private(self.meta_path, self.meta)

    def new_intake(self, name, why):
        if name not in self.routes.get("_tokens", {}):
            raise ValueError(f"unknown token name: {name}")
        rid = secrets.token_hex(6)
        t = secrets.token_urlsafe(32)
        now = time.time()
        with self.intake_lock:
            for old in [i for i, r in self.intake.items() if now > r["expires"] + 3600]:
                del self.intake[old]
            if sum(r["status"] == "pending" and now < r["expires"] for r in self.intake.values()) >= MAX_PENDING:
                raise ValueError("too many open links; wait for some to expire")
            self.intake[rid] = {"name": name, "for": why, "t": hashlib.sha256(t.encode()).hexdigest(),
                                "expires": now + INTAKE_TTL, "status": "pending"}
        conf = self.routes.get("_intake", {})
        public = conf.get("publicUrl", "").rstrip("/")
        if self.public_port:
            public = f"https://{urllib.parse.urlsplit(public).hostname}:{self.public_port}"
        url = f"{public}{conf.get('path', '/vault')}/{rid}?t={t}"
        return rid, url

    def intake_status(self, rid):
        r = self.intake.get(rid)
        if not r:
            return "unknown"
        if r["status"] == "pending" and time.time() > r["expires"]:
            r["status"] = "expired"
        return r["status"]

    def redeem(self, rid, t, value):
        """Save the value and spend the link, once; the reason if it can't be used."""
        with self.intake_lock:
            r, why = self.find_intake(rid, t)
            if not r or why:
                return why or "Unknown link."
            self.save_token(r["name"], value)
            r["status"], r["saved_at"] = "saved", time.time()

    def label(self, name):
        return (self.routes.get("_tokens", {}).get(name) or {}).get("label") or name

    def find_intake(self, rid, t):
        """(request, reason it can't be used) — the same wording as the inbox page."""
        r = self.intake.get(rid) if rid else None
        if not r or not t or not hmac.compare_digest(r["t"], hashlib.sha256(t.encode()).hexdigest()):
            return None, None
        status = self.intake_status(rid)
        if status == "saved":
            return r, f"Already saved at {time.strftime('%H:%M', time.localtime(r.get('saved_at') or time.time()))}. Nothing more to do."
        if status == "expired":
            return r, "This link has expired. Ask for a new one."
        return r, None


def read_exact(f, n):
    buf = b""
    while len(buf) < n:
        chunk = f.read(n - len(buf))
        if not chunk:
            raise EOFError
        buf += chunk
    return buf


def read_frame(f, limit):
    """One client->server WebSocket frame: (raw bytes, fin, opcode, unmasked payload)."""
    h = read_exact(f, 2)
    n = h[1] & 0x7F
    ext = b""
    if n == 126:
        ext = read_exact(f, 2)
        n = struct.unpack(">H", ext)[0]
    elif n == 127:
        ext = read_exact(f, 8)
        n = struct.unpack(">Q", ext)[0]
    if n > limit:
        raise EOFError
    mask = read_exact(f, 4) if h[1] & 0x80 else b""
    data = read_exact(f, n)
    payload = bytes(b ^ mask[i % 4] for i, b in enumerate(data)) if mask else data
    return h + ext + mask + data, bool(h[0] & 0x80), h[0] & 0x0F, payload


def text_frame(payload):
    """A masked client->server text frame."""
    n = len(payload)
    head = bytes([0x81])
    head += bytes([0x80 | n]) if n < 126 else (bytes([0x80 | 126]) + struct.pack(">H", n) if n < 65536 else bytes([0x80 | 127]) + struct.pack(">Q", n))
    mask = os.urandom(4)
    return head + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload))


def pipe(src_read, dst_send):
    try:
        while True:
            chunk = src_read(65536)
            if not chunk:
                break
            dst_send(chunk)
    except (OSError, ValueError):
        pass


def scrub(text, used):
    """Take the route's secrets out of a response header (a redirect can echo them)."""
    for v in sorted(used, key=len, reverse=True):
        for form in {v, urllib.parse.quote(v, safe=""), urllib.parse.quote(v), urllib.parse.quote_plus(v)}:
            if len(form) >= 6:
                text = text.replace(form, "REDACTED")
    return text


def climbs(path):
    """True if the path has a ".." segment, however it is encoded."""
    for _ in range(4):
        if any(seg.split(";")[0] == ".." for seg in re.split(r"[/\\]", path)):
            return True
        path = urllib.parse.unquote(path)
    return False


def is_local(addr):
    """True unless addr belongs to another machine (only our own addresses can be bound)."""
    try:
        with socket.socket(socket.AF_INET6 if ":" in addr else socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.bind((addr, 0))
        return True
    except OSError as e:
        return e.errno != errno.EADDRNOTAVAIL


class Upload:
    """The request body as a file, so it streams instead of filling memory."""

    def __init__(self, f, left):
        self.f, self.left = f, left

    def read(self, n):
        chunk = self.f.read(min(n, self.left)) if self.left else b""
        if self.left and not chunk:
            raise EOFError
        self.left -= len(chunk)
        return chunk


def make_proxy(st, fixed=None):
    class Proxy(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.0"

        def log_message(self, fmt, *a):  # path only, never headers
            sys.stderr.write(f"{self.command} {self.path.split('?')[0]} -> {a[1] if len(a) > 1 else ''}\n")

        def reply(self, code, body, ctype="application/json"):
            data = body if isinstance(body, bytes) else json.dumps(body).encode()
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def refused(self):
            """Why this request may not be served, as (code, message), or None."""
            host = self.headers.get("Host", "")
            if re.sub(r":\d+$", "", host).lower() not in LOOPBACK:
                return 403, "Host must be a loopback address"
            origin, site = self.headers.get("Origin"), self.headers.get("Sec-Fetch-Site")
            if fixed:
                if origin != f"http://{host}" and (origin is not None or site not in (None, "none", "same-origin")):
                    return 403, "request from another site"
            elif origin is not None or site not in (None, "none"):
                return 403, "web pages can't use this port; give the route its own \"port\""
            if self.headers.get("Transfer-Encoding"):
                return 411, "send a Content-Length; chunked bodies aren't supported"
            if not re.fullmatch(r"\d*", self.headers.get("Content-Length") or ""):
                return 400, "bad Content-Length"

        def length(self):
            return int(self.headers.get("Content-Length") or 0)

        def handle_intake(self):
            parts = self.path.split("?")[0].strip("/").split("/")
            if self.command == "POST" and parts == ["_intake", "new"]:
                if self.length() > MAX_JSON:
                    return self.reply(413, {"error": "too large"})
                try:
                    req = json.loads(self.rfile.read(self.length()) or b"{}")
                    rid, url = st.new_intake(str(req.get("name", "")), str(req.get("for", ""))[:200])
                except Exception as e:
                    return self.reply(400, {"error": str(e)})
                return self.reply(200, {"id": rid, "url": url, "ttlMinutes": INTAKE_TTL // 60})
            if self.command == "GET" and parts == ["_intake", "stats"]:
                return self.reply(200, {"since": st.started, "routes": st.stats,
                                        "tokens": {n: st.meta.get(n, {}) for n in st.routes.get("_tokens", {})},
                                        "missing": sorted(n for n in st.routes.get("_tokens", {}) if not st.store.get(n))})
            if self.command == "GET" and parts == ["_intake", "names"]:
                return self.reply(200, {"names": sorted(st.routes.get("_tokens", {}))})
            if self.command == "GET" and len(parts) == 2:
                return self.reply(200, {"id": parts[1], "status": st.intake_status(parts[1])})
            return self.reply(404, {"error": "not found"})

        def forward(self):
            if why := self.refused():
                return self.reply(why[0], {"error": why[1]})
            if fixed:
                route, rest = fixed, self.path.lstrip("/")
            else:
                if self.path.startswith("/_intake/"):
                    return self.handle_intake()
                route, _, rest = self.path.lstrip("/").partition("/")
            r = st.routes.get(route) if not route.startswith("_") else None
            if not r:
                return self.reply(404, {"error": f"no route {route!r}"})
            base = urllib.parse.urlsplit(r["upstream"])
            path, _, query = rest.partition("?")
            if climbs(path):
                return self.reply(400, {"error": "\"..\" in the path"})
            used = set()
            try:
                inject_h = {k: st.render(v, used) for k, v in r.get("headers", {}).items()}
                inject_q = {k: st.render(v, used) for k, v in r.get("query", {}).items()}
            except KeyError as e:
                return self.reply(503, {"error": f"token {e.args[0]!r} not set; ask for it with the intake page"})
            # Kept as sent, apart from the parameters we set.
            q = [p for p in query.split("&") if p and urllib.parse.unquote_plus(p.partition("=")[0]) not in inject_q]
            q += [urllib.parse.urlencode({k: v}) for k, v in inject_q.items()]
            target = (base.path.rstrip("/") + "/" + path) + ("?" + "&".join(q) if q else "")
            headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP}
            lower = {k.lower() for k in inject_h}
            headers = {k: v for k, v in headers.items() if k.lower() not in lower}
            headers.update(inject_h)
            headers["Host"] = base.netloc
            if self.headers.get("Upgrade", "").lower() == "websocket":
                return self.tunnel(route, r, base, target, headers, used)
            Conn = http.client.HTTPSConnection if base.scheme == "https" else http.client.HTTPConnection
            try:
                c = Conn(base.netloc, timeout=120)
                body = None
                if n := self.length():
                    body, headers["Content-Length"] = Upload(self.rfile, n), str(n)
                c.request(self.command, target, body=body, headers=headers)
                resp = c.getresponse()
            except Exception as e:
                st.count(route, 502)
                return self.reply(502, {"error": f"upstream: {type(e).__name__}"})
            st.count(route, resp.status)
            # Stream the body through instead of buffering it: a media
            # file can be gigabytes. Upstream's Content-Length is passed on
            # when it has one; otherwise closing the connection ends the body.
            self.send_response(resp.status, scrub(resp.reason, used))
            for k, v in resp.getheaders():
                if k.lower() not in HOP:
                    self.send_header(k, scrub(v, used))
            length = resp.getheader("Content-Length")
            if length is not None and not resp.getheader("Transfer-Encoding"):
                self.send_header("Content-Length", length)
            else:
                self.close_connection = True
            self.end_headers()
            try:
                if self.command != "HEAD":
                    while chunk := resp.read1(1 << 16):
                        self.wfile.write(chunk)
            except OSError:  # either side hung up mid-body; nothing more to say
                self.close_connection = True
            finally:
                c.close()

        def tunnel(self, route, r, base, target, headers, used):
            for k in ("Upgrade", "Connection", "Sec-WebSocket-Key", "Sec-WebSocket-Version",
                      "Sec-WebSocket-Extensions", "Sec-WebSocket-Protocol"):
                if self.headers.get(k):
                    headers[k] = self.headers[k]
            headers.pop("Sec-WebSocket-Extensions", None)  # no compression: we rewrite a frame
            port = base.port or (443 if base.scheme == "https" else 80)
            try:
                up = socket.create_connection((base.hostname, port), timeout=30)
                if base.scheme == "https":
                    up = ssl.create_default_context().wrap_socket(up, server_hostname=base.hostname)
                up.sendall((f"GET {target} HTTP/1.1\r\n" + "".join(f"{k}: {v}\r\n" for k, v in headers.items()) + "\r\n").encode())
                resp = b""
                while b"\r\n\r\n" not in resp:
                    chunk = up.recv(4096)
                    if not chunk:
                        raise EOFError
                    resp += chunk
            except Exception as e:
                st.count(route, 502)
                return self.reply(502, {"error": f"upstream: {type(e).__name__}"})
            self.close_connection = True
            head, _, rest = resp.partition(b"\r\n\r\n")
            self.wfile.write(scrub(head.decode("latin-1"), used).encode("latin-1") + b"\r\n\r\n" + rest)
            st.count(route, int(head.split()[1]))
            if not head.startswith(b"HTTP/1.1 101"):
                pipe(up.recv, self.wfile.write)
                return up.close()
            up.settimeout(None)
            self.connection.settimeout(None)

            def downstream():
                pipe(up.recv, self.connection.sendall)
                try:  # upstream is gone: tell the client
                    self.connection.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

            down = threading.Thread(target=downstream, daemon=True)
            down.start()
            auth = r.get("wsAuth")
            try:
                while auth:
                    raw, fin, op, payload = read_frame(self.rfile, MAX_AUTH_FRAME)
                    if fin and op == 1:
                        try:
                            msg = json.loads(payload)
                        except ValueError:
                            msg = None
                        if isinstance(msg, dict) and msg.get("type") == auth.get("type"):
                            raw = text_frame(json.dumps({k: st.render(v) if isinstance(v, str) else v for k, v in auth.items()}).encode())
                            auth = None
                    up.sendall(raw)
                pipe(self.rfile.read1, up.sendall)
            except (EOFError, OSError, KeyError):
                pass
            finally:
                for sock in (up, self.connection):
                    try:
                        sock.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass
                down.join(timeout=2)

        do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = do_OPTIONS = forward

    return Proxy


# Same look as the other secret page this host serves: same layout, Show
# button, JSON save, auto close. Only the pill differs.
PAGE_SCRIPT = ('document.addEventListener("click",e=>{const t=e.target.closest("[data-reveal]");if(!t)return;'
    'const i=document.getElementById("secret-value"),show=i.type==="password";i.type=show?"text":"password";'
    't.textContent=show?"Hide":"Show";t.setAttribute("aria-pressed",String(show));i.focus()});'
    'addEventListener("DOMContentLoaded",()=>{if(document.querySelector("main[data-close]"))setTimeout(()=>window.close(),1500)});'
    'document.addEventListener("submit",async e=>{e.preventDefault();const f=e.target,b=f.querySelector("button[type=submit]");'
    'b.disabled=true;b.textContent="Saving…";let r;try{const x=await fetch(f.action,{method:"POST",headers:{accept:"application/json"},'
    'body:new URLSearchParams(new FormData(f))});r=await x.json()}catch(_){r={ok:false,message:"Couldn\'t reach bifrost. Try again."}}'
    'const p=document.createElement("p");p.textContent=r.message;if(!r.ok&&r.retry){p.className="bad";document.querySelector(".err")?.remove();'
    'p.classList.add("err");f.before(p);b.disabled=false;b.textContent="Save on bifrost";return}'
    'const m=document.querySelector("main"),w=m.querySelector(".where"),h=document.createElement("h1");h.className=r.ok?"ok":"bad";'
    'h.textContent=r.ok?"Saved":"Not saved";m.replaceChildren(...(w?[w]:[]),h,p);'
    'if(r.ok)setTimeout(()=>{window.close();setTimeout(()=>{p.textContent="Saved. You can close this tab."},400)},900)});')
SCRIPT_HASH = base64.b64encode(hashlib.sha256(PAGE_SCRIPT.encode()).digest()).decode()
VAULT_PILL = '<p class="where where-vault">Vault · credential proxy</p>'


def shell(title, body, close=False):
    return f"""<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex"><title>{html.escape(title)}</title><script>{PAGE_SCRIPT}</script><style>
:root{{color-scheme:light dark;font-family:system-ui,sans-serif}}
body{{max-width:28rem;margin:0 auto;padding:1.5rem 1.25rem;line-height:1.45}}
h1{{font-size:1.25rem;margin:0 0 .75rem}}
p{{margin:.5rem 0}}.muted{{opacity:.7;font-size:.9rem}}
code{{font-size:.9em;word-break:break-all}}
.secret-row{{display:flex;gap:.5rem;align-items:stretch}}
.secret-row input{{flex:1;min-width:0;box-sizing:border-box;font:1rem ui-monospace,monospace;padding:.7rem;border-radius:.5rem;border:1px solid #8888}}
.secret-row button{{width:auto;margin:0;padding:0 .9rem;background:#8883;color:inherit}}
button{{width:100%;padding:.8rem;font-size:1rem;border:0;border-radius:.5rem;background:#2563eb;color:#fff;margin-top:.5rem}}
.ok{{color:#16a34a}}.bad{{color:#dc2626}}
.where{{display:inline-block;font-size:.75rem;font-weight:600;letter-spacing:.05em;text-transform:uppercase;padding:.2rem .55rem;border-radius:999px;margin:0 0 .6rem}}
.where-file{{background:#2563eb22;color:#2563eb}}.where-vault{{background:#16a34a22;color:#16a34a}}
</style></head><body><main{" data-close" if close else ""}>{body}</main></body></html>"""


def result_page(ok, msg, close=False):
    head = "Saved" if ok else "Not saved"
    return shell(head, f'{VAULT_PILL}<h1 class="{"ok" if ok else "bad"}">{head}</h1><p>{html.escape(msg)}</p>', close)


PAGE_HEADERS = {
    "Content-Type": "text/html; charset=utf-8",
    "Cache-Control": "no-store",
    "Referrer-Policy": "no-referrer",
    "X-Frame-Options": "DENY",
    "X-Content-Type-Options": "nosniff",
    "Content-Security-Policy": f"default-src 'none'; style-src 'unsafe-inline'; script-src 'sha256-{SCRIPT_HASH}'; "
                               "connect-src 'self'; form-action 'self'; frame-ancestors 'none'",
}


def make_intake(st):
    class Intake(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.0"

        def log_message(self, fmt, *a):
            sys.stderr.write(f"intake {self.command} -> {a[1] if len(a) > 1 else ''}\n")

        def send(self, code, body, ctype=None):
            data = body.encode() if isinstance(body, str) else json.dumps(body).encode()
            self.send_response(code)
            headers = dict(PAGE_HEADERS)
            if ctype:
                headers["Content-Type"] = ctype
            for k, v in headers.items():
                self.send_header(k, v)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def target(self):
            u = urllib.parse.urlsplit(self.path)
            parts = u.path.strip("/").split("/")
            if parts and parts[0] == "vault":
                parts = parts[1:]
            q = dict(urllib.parse.parse_qsl(u.query))
            return (parts[0] if len(parts) == 1 else None), q.get("t", "")

        def stranger(self):
            """tailscaled sets these headers itself and drops any the client sent."""
            login = self.headers.get("Tailscale-User-Login")
            users = st.routes.get("_intake", {}).get("users")
            return not login or (users and login not in users) or is_local(self.headers.get("X-Forwarded-For", ""))

        def do_GET(self):
            if self.stranger():
                return self.send(403, result_page(False, "Open this link on your own device, signed in to the tailnet."))
            rid, t = self.target()
            r, why = st.find_intake(rid, t)
            if not r:
                return self.send(404, result_page(False, "Unknown link."))
            if why:
                return self.send(200 if r["status"] == "saved" else 410, result_page(r["status"] == "saved", why, close=r["status"] == "saved"))
            label = st.label(r["name"])
            until = time.strftime("%H:%M", time.localtime(r["expires"]))
            self.send(200, shell(f"Vault: {label}", f"""{VAULT_PILL}<h1>{html.escape(label)}</h1>
{f"<p>{html.escape(r['for'])}</p>" if r["for"] else ""}
<p class="muted">Stored in bifrost's credential proxy as <code>{html.escape(r['name'])}</code>. The assistant can't read it and only learns that it was saved.</p>
<form method="post" action="" autocomplete="off">
<input type="hidden" name="t" value="{html.escape(t)}">
<div class="secret-row"><input type="password" id="secret-value" name="value" autocomplete="new-password" autocapitalize="off" autocorrect="off" spellcheck="false" required autofocus aria-label="Secret"><button type="button" data-reveal aria-pressed="false" aria-controls="secret-value">Show</button></div>
<button type="submit">Save on bifrost</button>
</form>
<p class="muted">Works once, until {until}.</p>"""))

        def do_POST(self):
            if self.stranger():
                return self.send(403, result_page(False, "Open this link on your own device, signed in to the tailnet."))
            rid, t = self.target()
            n = self.headers.get("Content-Length") or "0"
            if not n.isdecimal() or int(n) > MAX_JSON:
                return self.send(413, result_page(False, "Too large."))
            form = dict(urllib.parse.parse_qsl(self.rfile.read(int(n)).decode()))
            wants_json = "application/json" in (self.headers.get("Accept") or "")
            r, why = st.find_intake(rid, form.get("t") or t)
            value = form.get("value", "").strip()
            if r and not why and value:
                why = st.redeem(rid, form.get("t") or t, value)
            if not r or why or not value:
                msg = "Unknown link." if not r else why or "Empty value: nothing saved."
                retry = bool(r) and not why
                if wants_json:
                    return self.send(400, {"ok": False, "message": msg, "retry": retry}, "application/json")
                return self.send(400, result_page(False, msg))
            sys.stderr.write(f"intake {rid} ({r['name']}) saved\n")
            if wants_json:
                return self.send(200, {"ok": True, "message": "It's in the vault now. Closing…"}, "application/json")
            self.send(200, result_page(True, "It's in the vault now. You can close this page."))

    return Intake


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        # A client that hangs up early (a video player seeking, curl -r) is
        # normal, not worth a traceback in the journal.
        if isinstance(sys.exc_info()[1], (BrokenPipeError, ConnectionResetError)):
            return
        super().handle_error(request, client_address)


class UnixServer(Server):
    address_family = socket.AF_UNIX

    def server_bind(self):
        if os.path.exists(self.server_address):
            os.unlink(self.server_address)
        socketserver.TCPServer.server_bind(self)
        os.chmod(self.server_address, 0o600)


def serve(args):
    st = State(args.routes, args.state, args.public_port)
    proxy = Server(("127.0.0.1", args.port), make_proxy(st))
    intake = UnixServer(args.intake_socket, make_intake(st))
    threading.Thread(target=intake.serve_forever, daemon=True).start()
    for name, r in st.routes.items():
        if not name.startswith("_") and r.get("port"):
            srv = Server(("127.0.0.1", int(r["port"])), make_proxy(st, fixed=name))
            threading.Thread(target=srv.serve_forever, daemon=True).start()
    print(f"credproxy: {len([k for k in st.routes if not k.startswith('_')])} routes, "
          f"{len(st.store)} tokens; proxy :{args.port}, intake {args.intake_socket}", flush=True)
    proxy.serve_forever()


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("seed")
    s.add_argument("--routes", required=True)
    s.add_argument("--state", required=True)
    s.add_argument("--blob")
    s.add_argument("--backup", help="JSON of name -> value (the sops copy of the store)")
    v = sub.add_parser("serve")
    v.add_argument("--routes", required=True)
    v.add_argument("--state", required=True)
    v.add_argument("--port", type=int, default=8790)
    v.add_argument("--intake-socket", required=True)
    v.add_argument("--public-port", type=int, help="HTTPS port the intake page is published on")
    a = ap.parse_args()
    (seed if a.cmd == "seed" else serve)(a)


if __name__ == "__main__":
    main()
