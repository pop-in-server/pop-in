#!/usr/bin/env python3
"""pop-in dashboard: manage the box from a browser. Standard library only.

Two ways to run it:

1. Private, through SSH (no login, the SSH connection is the login). It listens on
   a Unix socket in ~/.pop-in (mode 0700). From your computer:

       ssh -t -L 8090:/home/you/.pop-in/ui.sock you@your-server python3 /opt/pop-in/ui/server.py

   then open http://localhost:8090.

2. Public, at https://panel.your-domain: `sudo pop-in panel on` sets it up as a
   service (user pop-in-panel, 127.0.0.1:8091 behind Dokku's nginx), with a password
   login and, optionally, Cloudflare Access checks (--access-team / --access-aud).

Either way it only calls the pop-in CLI through `sudo -n`, limited by sudoers to the
commands in mcp/sudoers.example. Destructive commands (remove, unhost, restore) are
deliberately not exposed: do those by hand.
"""
import argparse
import base64
import hashlib
import hmac
import html
import json
import os
import re
import secrets
import shutil
import socketserver
import subprocess
import sys
import threading
import time
import urllib.request
from email.parser import BytesParser
from email.policy import HTTP
from http.server import BaseHTTPRequestHandler
from urllib.parse import parse_qs, quote, urlsplit

SOCK = os.path.expanduser("~/.pop-in/ui.sock")
UPLOADS = os.path.expanduser("~/.pop-in/uploads")
MAX_BODY = 16 * 1024
MAX_UPLOAD = 50 * 1024 * 1024
UPLOAD_EXTS = (".zip", ".tar.gz", ".tgz", ".tar", ".html", ".htm")
DB_TYPES = ("postgres", "mysql", "mongo", "redis")
SESSION_TTL = 7 * 24 * 3600
COOKIE = "__Host-popin"          # __Host-: Secure, Path=/, no Domain, so subdomains can't set it

# fullmatch everywhere: `$` would let a trailing newline through. ASCII-only, and no leading "-".
NAME = re.compile(r"[a-z][a-z0-9-]{0,40}")
IMAGE = re.compile(r"[a-z0-9][\w.\-/:@]*", re.ASCII)
MEMORY = re.compile(r"[0-9]+[kmg]?")
URL = re.compile(r"https?://\S+")
KEY = re.compile(r"[A-Za-z_][A-Za-z0-9_]{0,100}", re.ASCII)
BRANCH = re.compile(r"[A-Za-z0-9][A-Za-z0-9._/-]{0,100}", re.ASCII)
ANSI = re.compile(r"\x1b\[[0-9;]*m")


class Cfg:
    public = ""            # panel host name in public mode, "" for the private SSH mode
    hosts = {"localhost", "127.0.0.1"}
    password_file = ""
    access_team = ""
    access_aud = ""
    csrf = secrets.token_urlsafe(32)   # private mode: one token per run


SESSIONS: dict = {}          # token -> {"exp": float, "csrf": str}
FAILS: dict = {}             # ip -> [timestamps of failed logins]
LOCK = threading.Lock()
HEADERS = {
    "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; img-src data:; "
                               "form-action 'self'; frame-ancestors 'none'; base-uri 'none'",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "X-Content-Type-Options": "nosniff",
    "Cache-Control": "no-store",
}
CSS = """
:root{--bg:#1f1d18;--card:#2a2721;--line:#3a362e;--text:#f5efe0;--muted:#9a9384;--accent:#e8c547;--ok:#8fd18b;--bad:#ff8a7a}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--text);font:15px/1.5 system-ui,-apple-system,"Segoe UI",sans-serif}
main{max-width:1040px;margin:0 auto;padding:20px 14px 40px}
header{display:flex;align-items:center;gap:12px;margin-bottom:18px;flex-wrap:wrap}
h1{color:var(--accent);margin:0;font-size:26px}h1 a{color:inherit;text-decoration:none}
h2{font-size:16px;margin:0 0 12px}.sub{color:var(--muted);font-size:14px}
header form{margin-left:auto}
section{background:var(--card);border-radius:10px;padding:16px;margin-bottom:14px}
pre{font:13px/1.45 ui-monospace,Menlo,Consolas,monospace;white-space:pre-wrap;word-break:break-word;margin:0}
table{width:100%;border-collapse:collapse}th,td{text-align:left;padding:7px 8px;border-bottom:1px solid var(--line);vertical-align:middle}
th{color:var(--muted);font-weight:500;font-size:13px}a{color:var(--accent)}.muted{color:var(--muted)}.err{color:var(--bad)}
form{display:flex;flex-wrap:wrap;gap:8px;align-items:center;margin:0}
input,select{background:var(--bg);color:var(--text);border:1px solid var(--line);border-radius:7px;padding:8px 10px;font:inherit;min-width:0;flex:1 1 150px}
input[type=checkbox]{flex:0 0 auto}
button{background:var(--accent);color:var(--bg);border:0;border-radius:7px;padding:8px 14px;font:inherit;font-weight:600;cursor:pointer;white-space:nowrap}
button.ghost{background:transparent;color:var(--text);border:1px solid var(--line)}button.small{padding:4px 10px;font-size:13px}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(270px,1fr));gap:14px}.grid section{margin:0}
.stats{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:10px;margin-bottom:14px}
.stat{background:var(--card);border-radius:10px;padding:12px 14px}.stat b{display:block;font-size:20px}
.bar{height:6px;background:var(--line);border-radius:3px;margin-top:8px;overflow:hidden}.bar i{display:block;height:100%;background:var(--accent)}
.chip{display:inline-block;padding:1px 8px;border-radius:999px;font-size:12px;border:1px solid var(--line);color:var(--muted);margin-right:4px;white-space:nowrap}
.chip.ok{color:var(--ok);border-color:#3f5a3d}.chip.bad{color:var(--bad);border-color:#5a3d38}.chip.warn{color:var(--accent);border-color:#5a5030}
.row{display:flex;gap:8px;flex-wrap:wrap;align-items:center}.wide{overflow-x:auto}
.login{max-width:360px;margin:12vh auto}.login form{flex-direction:column;align-items:stretch}
@media (max-width:600px){td.hide,th.hide{display:none}}
"""
esc = html.escape


# --- talking to the CLI -------------------------------------------------------

def popin(*args: str, timeout: int = 600) -> str:
    """Run `sudo -n pop-in <args>` and return combined, colour-stripped output."""
    try:
        proc = subprocess.run(["sudo", "-n", "/usr/local/bin/pop-in", *args],
                              capture_output=True, text=True, errors="replace", timeout=timeout)
    except subprocess.TimeoutExpired:
        return f"[timeout after {timeout}s]"
    out = ANSI.sub("", (proc.stdout + proc.stderr).strip())
    if proc.returncode != 0:
        return f"[exit {proc.returncode}]\n{out}"
    return out or "ok"


def popin_json(*args: str):
    raw = popin(*args)
    try:
        return json.loads(raw)
    except ValueError:
        return None


def check(ok: bool, msg: str) -> None:
    if not ok:
        raise ValueError(msg)


def check_app(app: str) -> str:
    check(bool(NAME.fullmatch(app)), f"invalid app name: {app!r} (lowercase letters, digits, dashes)")
    return app


def do_action(f: dict) -> str:
    """Validate a posted form like mcp/server.py does, then call pop-in."""
    action = f.get("action", "")
    if action == "run":
        app, image, port, memory = (f.get(k, "") for k in ("app", "image", "port", "memory"))
        check_app(app)
        check(bool(IMAGE.fullmatch(image)), f"invalid image: {image!r}")
        check(port.isascii() and port.isdigit() and 1 <= int(port) <= 65535, f"invalid port: {port!r}")
        check(not memory or bool(MEMORY.fullmatch(memory)), f"invalid memory: {memory!r}")
        return popin("run", app, image, str(int(port)), *([memory] if memory else []))
    if action == "add":
        module = f.get("module", "")
        check(bool(NAME.fullmatch(module)), f"invalid module: {module!r}")
        return popin("add", module)
    if action == "link":
        name, url = f.get("name", ""), f.get("url", "")
        check(bool(NAME.fullmatch(name)), f"invalid name: {name!r} (lowercase letters, digits, dashes)")
        check(bool(URL.fullmatch(url)), "url must start with http:// or https://")
        return popin("link", name, url)
    if action in ("doctor", "backup", "fix-proxy"):
        return popin(action)
    app = f.get("app", "")
    if action == "redeploy":
        return popin("host", check_app(app), timeout=1800)
    if action in ("rollback", "unwatch", "watch-log"):
        return popin(action, check_app(app), timeout=1800)
    if action == "env-set":
        key, value = f.get("key", ""), f.get("value", "")
        check(bool(KEY.fullmatch(key)) and not key.startswith("DOKKU_"), f"invalid setting name: {key!r}")
        check("\n" not in value and "\r" not in value, "values can't contain line breaks")
        return popin("env", check_app(app), "set", f"{key}={value}")
    if action == "env-unset":
        key = f.get("key", "")
        check(bool(KEY.fullmatch(key)), f"invalid setting name: {key!r}")
        return popin("env", check_app(app), "unset", key)
    if action == "db":
        db = f.get("type", "")
        check(db in DB_TYPES, f"invalid database: {db!r}")
        return popin("db", check_app(app), db)
    raise ValueError(f"unknown action: {action!r}")


def do_host(f: dict, upload) -> str:
    """Put a link or an uploaded file online with `pop-in host`."""
    name, link, db = f.get("name", ""), f.get("link", ""), f.get("database", "auto")
    branch = f.get("branch", "")
    check_app(name)
    check(db == "auto" or db == "none" or db in DB_TYPES, f"invalid database: {db!r}")
    has_file = bool(upload and upload[1])
    check(bool(link) != has_file, "give either a link or a file (not both)")
    extra = (["--no-db"] if db == "none" else ["--db", db] if db != "auto" else []) \
        + (["--dry-run"] if f.get("preview") else [])
    if link:
        check(link.startswith("https://") and URL.fullmatch(link) is not None, "link must start with https://")
        check(not branch or (BRANCH.fullmatch(branch) is not None and ".." not in branch), "invalid branch")
        extra += (["--branch", branch] if branch else []) + ([] if f.get("watch") else ["--no-watch"])
        return popin("host", name, link, *extra, timeout=1800)
    fname = upload[0].lower()
    ext = next((e for e in UPLOAD_EXTS if fname.endswith(e)), None)
    check(ext is not None, "upload a .zip, .tar.gz, .tgz, .tar or .html file")
    os.makedirs(UPLOADS, mode=0o700, exist_ok=True)
    work = os.path.join(UPLOADS, secrets.token_hex(8))
    os.mkdir(work, 0o700)
    try:
        path = os.path.join(work, "upload" + ext)
        with open(path, "xb") as out:
            out.write(upload[1])
        return popin("host", name, path, *extra, timeout=1800)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def parse_multipart(ctype: str, body: bytes):
    """Fields and the (filename, bytes) of the uploaded file, if any."""
    msg = BytesParser(policy=HTTP).parsebytes(b"Content-Type: " + ctype.encode("latin-1") + b"\r\n\r\n" + body)
    check(msg.is_multipart(), "expected a multipart form")
    fields, upload = {}, None
    for part in msg.iter_parts():
        key = part.get_param("name", header="content-disposition") or ""
        data = part.get_payload(decode=True) or b""
        if part.get_filename() is not None:
            upload = (part.get_filename(), data)
        else:
            fields[key] = data.decode("utf-8", "replace").strip()
    return fields, upload


# --- login (public mode) ------------------------------------------------------

def password_ok(pw: str) -> bool:
    try:
        with open(Cfg.password_file) as fh:
            algo, n, r, p, salt, want = fh.read().strip().split("$")
        check(algo == "scrypt", "unknown hash")
        want_b = bytes.fromhex(want)
        got = hashlib.scrypt(pw.encode(), salt=bytes.fromhex(salt), n=int(n), r=int(r), p=int(p),
                             maxmem=64 * 1024 * 1024, dklen=len(want_b))
        return hmac.compare_digest(got, want_b)
    except (OSError, ValueError):
        return False


def too_many_fails(ip: str) -> bool:
    now = time.time()
    with LOCK:
        for k in list(FAILS):
            FAILS[k] = [t for t in FAILS[k] if now - t < 900]
            if not FAILS[k]:
                del FAILS[k]
        return len(FAILS.get(ip, [])) >= 5 or sum(map(len, FAILS.values())) >= 50


def b64url(s: str) -> bytes:
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


ACCESS_KEYS = {"keys": {}, "at": 0.0}
SHA256_DER = bytes.fromhex("3031300d060960864801650304020105000420")


def access_keys(refresh: bool = False) -> dict:
    """Cloudflare Access signing keys (RSA n, e by kid), cached for an hour."""
    now = time.time()
    if now - ACCESS_KEYS["at"] > 3600 or (refresh and now - ACCESS_KEYS["at"] > 60):
        url = f"https://{Cfg.access_team}.cloudflareaccess.com/cdn-cgi/access/certs"
        with urllib.request.urlopen(url, timeout=10) as resp:
            data = json.load(resp)
        ACCESS_KEYS["keys"] = {k["kid"]: (int.from_bytes(b64url(k["n"]), "big"), int.from_bytes(b64url(k["e"]), "big"))
                               for k in data.get("keys", []) if k.get("kty") == "RSA" and "kid" in k}
        ACCESS_KEYS["at"] = now
    return ACCESS_KEYS["keys"]


def rsa_sha256_ok(n: int, e: int, msg: bytes, sig: bytes) -> bool:
    """RSASSA-PKCS1-v1_5 / SHA-256 signature check (what RS256 JWTs use)."""
    k = (n.bit_length() + 7) // 8
    if len(sig) != k or k < 256:
        return False
    em = pow(int.from_bytes(sig, "big"), e, n).to_bytes(k, "big")
    want = b"\x00\x01" + b"\xff" * (k - 3 - len(SHA256_DER) - 32) + b"\x00" + SHA256_DER + hashlib.sha256(msg).digest()
    return hmac.compare_digest(em, want)


def access_ok(token: str) -> bool:
    """Is this a valid Cloudflare Access JWT for our application?"""
    try:
        h, p, s = token.split(".")
        header, claims = json.loads(b64url(h)), json.loads(b64url(p))
        if header.get("alg") != "RS256":
            return False
        key = access_keys().get(header.get("kid")) or access_keys(refresh=True).get(header.get("kid"))
        if not key or not rsa_sha256_ok(key[0], key[1], f"{h}.{p}".encode(), b64url(s)):
            return False
        aud = claims.get("aud")
        aud = aud if isinstance(aud, list) else [aud]
        now = time.time()
        return (Cfg.access_aud in aud and float(claims.get("exp", 0)) > now
                and float(claims.get("nbf", 0)) <= now + 60
                and claims.get("iss") == f"https://{Cfg.access_team}.cloudflareaccess.com")
    except Exception:  # malformed token, network error: no access
        return False


# --- pages --------------------------------------------------------------------

def ago(ts) -> str:
    try:
        s = int(time.time() - float(ts))
    except (TypeError, ValueError):
        return ""
    for size, unit in ((86400, "d"), (3600, "h"), (60, "min")):
        if s >= size:
            return f"{s // size} {unit} ago"
    return "just now"


def human(n: float) -> str:
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return f"{n:.0f} {unit}" if unit in ("B", "KB") else f"{n:.1f} {unit}"
        n /= 1024
    return ""


def stats_html() -> str:
    cards = []
    try:
        load = float(open("/proc/loadavg").read().split()[0])
        cores = os.cpu_count() or 1
        cards.append(("CPU", f"{min(100, load / cores * 100):.0f}%", f"load {load:.2f} on {cores} cores", load / cores))
    except OSError:
        pass
    try:
        mem = {l.split(":")[0]: int(l.split()[1]) * 1024 for l in open("/proc/meminfo")}
        used = mem["MemTotal"] - mem["MemAvailable"]
        cards.append(("Memory", human(used), f"of {human(mem['MemTotal'])}", used / mem["MemTotal"]))
    except (OSError, KeyError, ValueError):
        pass
    du = shutil.disk_usage("/")
    cards.append(("Disk", human(du.used), f"of {human(du.total)}", du.used / du.total))
    try:
        up = float(open("/proc/uptime").read().split()[0])
        cards.append(("Up", f"{int(up // 86400)}d {int(up % 86400 // 3600)}h", "since last boot", None))
    except OSError:
        pass
    out = []
    for title, big, small, frac in cards:
        bar = f'<div class="bar"><i style="width:{min(100, frac * 100):.0f}%"></i></div>' if frac is not None else ""
        out.append(f'<div class="stat"><span class="muted">{title}</span><b>{esc(big)}</b>'
                   f'<span class="muted">{esc(small)}</span>{bar}</div>')
    return f'<div class="stats">{"".join(out)}</div>'


def chip(text: str, kind: str = "") -> str:
    return f'<span class="chip {kind}">{esc(text)}</span>'


def app_chips(a: dict) -> str:
    c = [chip("running", "ok") if str(a.get("running")) == "true" else chip("stopped", "bad")]
    if a.get("hosted"):
        c.append(chip(f"auto-deploy · {a['auto_deploy']}") if a.get("auto_deploy") else chip("manual"))
        if a.get("last_deploy") == "failed":
            c.append(chip("last deploy failed", "bad"))
        if int(a.get("missing_settings") or 0):
            c.append(chip(f"{a['missing_settings']} setting(s) missing", "warn"))
    return "".join(c)


def apps_html(apps) -> str:
    if apps is None:
        return f"<pre>{esc(popin('status', '--json'))}</pre>"
    rows = "".join(
        f"<tr><td><a href=\"/app?name={quote(str(a.get('app', '')))}\"><b>{esc(str(a.get('app', '')))}</b></a></td>"
        f"<td>{app_chips(a)}</td><td class=\"hide\">{esc(str(a.get('memory_used', '')))}</td>"
        f"<td class=\"hide\"><a href=\"{esc(str(a.get('url', '')))}\" rel=\"noreferrer\">{esc(str(a.get('url', '')).removeprefix('https://'))}</a></td>"
        f"<td class=\"hide muted\">{esc(ago(a.get('deployed_at')) if a.get('deployed_at') else '')}</td></tr>" for a in apps)
    return ('<div class="wide"><table><tr><th>App</th><th>Status</th><th class="hide">Memory</th>'
            '<th class="hide">Address</th><th class="hide">Deployed</th></tr>'
            f'{rows or "<tr><td colspan=5 class=muted>Nothing online yet. Put something online above.</td></tr>"}</table></div>')


class Page:
    """Builds pages for one request (knows its CSRF token)."""

    def __init__(self, csrf: str, signed_in: bool):
        self.csrf, self.signed_in = csrf, signed_in

    def form(self, action: str, inner: str, button: str, app: str = "", cls: str = "") -> str:
        extra = f'<input type="hidden" name="app" value="{esc(app)}">' if app else ""
        return (f'<form method="post" action="/action"><input type="hidden" name="csrf" value="{esc(self.csrf)}">'
                f'<input type="hidden" name="action" value="{esc(action)}">{extra}{inner}'
                f'<button type="submit" class="{cls}">{esc(button)}</button></form>')

    def render(self, title: str, body: str) -> bytes:
        out = ""
        if Cfg.public and self.signed_in:
            out = (f'<form method="post" action="/logout"><input type="hidden" name="csrf" value="{esc(self.csrf)}">'
                   f'<button class="ghost small">Sign out</button></form>')
        sub = esc(Cfg.public or "private (SSH)")
        return (f'<!doctype html><html lang="en"><head><meta charset="utf-8">'
                f'<meta name="viewport" content="width=device-width,initial-scale=1">'
                f'<title>{esc(title)}</title><style>{CSS}</style></head><body><main>'
                f'<header><h1><a href="/">pop-in</a></h1><span class="sub">{sub}</span>{out}</header>'
                f'{body}</main></body></html>').encode()

    @staticmethod
    def result(output: str = "", error: str = "") -> str:
        if error:
            return f'<section><h2>Result</h2><pre class="err">error: {esc(error)}</pre></section>'
        if output:
            return f"<section><h2>Result</h2><pre>{esc(output)}</pre></section>"
        return ""

    def home(self, output: str = "", error: str = "") -> bytes:
        field = lambda n, ph, req=True: (f'<input name="{n}" placeholder="{ph}" aria-label="{ph}"'
                                         f'{" required" if req else ""}>')
        dbs = "".join(f'<option value="{d}">{d}</option>' for d in DB_TYPES)
        host = (f'<section><h2>Put something online</h2><p class="muted" style="margin-top:-6px">A GitHub link, a '
                f'folder as .zip, or one .html file. pop-in works out what it is, builds it and adds the database '
                f'it needs. GitHub links update by themselves on every push.</p>'
                f'<form method="post" action="/host" enctype="multipart/form-data">'
                f'<input type="hidden" name="csrf" value="{esc(self.csrf)}">'
                f'<input name="name" required aria-label="name" style="flex:1 1 200px" '
                f'placeholder="name → name.{esc(Cfg.public.split(".", 1)[-1] if Cfg.public else "your-domain")}">'
                f'<input name="link" placeholder="https://github.com/you/project" aria-label="link" style="flex:3 1 320px">'
                f'<input name="branch" placeholder="branch (default)" aria-label="branch" style="flex:0 1 150px">'
                f'<input type="file" name="file" aria-label="file" accept=".zip,.tar.gz,.tgz,.tar,.html,.htm">'
                f'<select name="database" aria-label="database"><option value="auto">database: detect</option>'
                f'<option value="none">no database</option>{dbs}</select>'
                f'<label class="muted"><input type="checkbox" name="watch" value="1" checked> auto-deploy pushes</label>'
                f'<label class="muted"><input type="checkbox" name="preview" value="1"> preview only</label>'
                f'<button type="submit">Put online</button></form></section>')
        opts = []
        for line in popin("list").splitlines()[1:]:
            parts = line.split()
            if len(parts) >= 2 and NAME.fullmatch(parts[0]):
                mark = " (installed)" if parts[1] == "installed" else ""
                opts.append(f'<option value="{esc(parts[0])}">{esc(parts[0] + mark)}</option>')
        modules = f'<select name="module" aria-label="module">{"".join(opts)}</select>'
        return self.render("pop-in", stats_html() + self.result(output, error) + host
                           + f"<section><h2>Apps</h2>{apps_html(popin_json('status', '--json'))}</section>"
                           + '<div class="grid">'
                           + "<section><h2>Run a Docker image</h2>" + self.form("run", field("app", "app name") + field("image", "image, e.g. nginx:1")
                                                                              + field("port", "port") + field("memory", "memory, e.g. 256m", False), "Deploy") + "</section>"
                           + "<section><h2>Add a module</h2>" + self.form("add", modules, "Add") + "</section>"
                           + "<section><h2>Add a dashboard link</h2>" + self.form("link", field("name", "name") + field("url", "https://..."), "Add link") + "</section>"
                           + '<section><h2>Maintenance</h2><div class="row">' + self.form("doctor", "", "Health check")
                           + self.form("backup", "", "Back up now", cls="ghost") + self.form("fix-proxy", "", "Fix 502s", cls="ghost")
                           + "</div></section></div>")

    def app(self, name: str, output: str = "", error: str = "") -> bytes:
        apps = popin_json("status", "--json") or []
        a = next((x for x in apps if x.get("app") == name), None)
        if a is None:
            return self.home(error=f"no app called {name!r}")
        env = popin_json("env", name, "--json") or {"set": [], "missing": [], "maybe": []}
        url = str(a.get("url", ""))
        facts = [f'<a href="{esc(url)}" rel="noreferrer">{esc(url)}</a>', app_chips(a)]
        if a.get("deployed_at"):
            facts.append(f'<span class="muted">deployed {esc(ago(a["deployed_at"]))}</span>')
        actions = [f'<a href="/logs?app={quote(name)}&amp;live=1"><button type="button" class="ghost">Live logs</button></a>']
        if a.get("hosted"):
            actions.append(self.form("redeploy", "", "Redeploy", name))
            if a.get("can_rollback"):
                actions.append(self.form("rollback", "", "Roll back", name, "ghost"))
            if a.get("auto_deploy"):
                actions.append(self.form("watch-log", "", "Last auto-deploy", name, "ghost"))
                actions.append(self.form("unwatch", "", "Stop auto-deploy", name, "ghost"))
        missing = "".join(
            f'<tr><td><b>{esc(k)}</b> {chip("expected", "warn")}</td><td>'
            + self.form("env-set", f'<input type="hidden" name="key" value="{esc(k)}">'
                                   f'<input name="value" placeholder="value" aria-label="value for {esc(k)}" autocomplete="off" required>', "Save", name, "small")
            + "</td></tr>" for k in env.get("missing", []))
        have = "".join(
            f'<tr><td>{esc(k)}</td><td><div class="row"><span class="muted">hidden</span>'
            + self.form("env-unset", f'<input type="hidden" name="key" value="{esc(k)}">', "Remove", name, "ghost small")
            + "</div></td></tr>" for k in env.get("set", []) if k != "PORT")
        maybe = env.get("maybe", [])
        hint = (f'<p class="muted">The code may also read: {esc(", ".join(maybe))}</p>' if maybe else "")
        settings = (f'<section><h2>Settings and secrets</h2><p class="muted" style="margin-top:-6px">Values are hidden '
                    f'once saved. Saving restarts the app.</p><div class="wide"><table>{missing}{have or ""}'
                    f'{"" if missing or have else "<tr><td class=muted>No settings yet.</td></tr>"}</table></div>{hint}'
                    + self.form("env-set", '<input name="key" placeholder="NAME" aria-label="setting name" required style="flex:0 1 200px">'
                                           '<input name="value" placeholder="value" aria-label="value" autocomplete="off">', "Add setting", name)
                    + "</section>")
        dbs = "".join(f'<option value="{d}">{d}</option>' for d in DB_TYPES)
        db = ('<section><h2>Database</h2>'
              + self.form("db", f'<select name="type" aria-label="database type">{dbs}</select>', "Add database", name, "ghost")
              + '<p class="muted">Creates it, connects it (DATABASE_URL, MONGO_URL or REDIS_URL) and includes it in backups.</p></section>')
        return self.render(f"{name} · pop-in",
                           f'<p><a href="/">&larr; all apps</a></p>{self.result(output, error)}'
                           f'<section><h2 style="font-size:22px">{esc(name)}</h2><div class="row">{" ".join(facts)}</div>'
                           f'<div class="row" style="margin-top:12px">{"".join(actions)}</div></section>'
                           f'{settings}<div class="grid">{db}</div>')

    def logs(self, app: str, lines: int, live: bool) -> bytes:
        out = popin("logs", app, str(lines), timeout=60)
        refresh = '<meta http-equiv="refresh" content="5">' if live else ""
        toggle = (f'<a href="/logs?app={quote(app)}">pause</a>' if live
                  else f'<a href="/logs?app={quote(app)}&amp;live=1">live</a>')
        return self.render(f"logs: {app}", f'{refresh}<p><a href="/app?name={quote(app)}">&larr; {esc(app)}</a> · {toggle}</p>'
                           f'<section><h2>Logs: {esc(app)} (last {lines}{", refreshing every 5 s" if live else ""})</h2>'
                           f'<pre>{esc(out)}</pre></section>')

    def login(self, error: str = "") -> bytes:
        err = f'<p class="err">{esc(error)}</p>' if error else ""
        return self.render("sign in · pop-in", f'<section class="login"><h2>Sign in</h2>{err}'
                           f'<form method="post" action="/login"><input type="password" name="password" '
                           f'placeholder="password" aria-label="password" autofocus required autocomplete="current-password">'
                           f'<button type="submit">Sign in</button></form></section>')


# --- HTTP ---------------------------------------------------------------------

class Handler(BaseHTTPRequestHandler):
    timeout = 60  # a client that never finishes its request can't hold a thread forever
    server_version = "pop-in"
    sys_version = ""

    def send(self, code: int, body: bytes, cookie: str = "", location: str = "") -> None:
        self.send_response(code)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        for k, v in HEADERS.items():
            self.send_header(k, v)
        if Cfg.public:
            self.send_header("Strict-Transport-Security", "max-age=31536000")
        if cookie:
            self.send_header("Set-Cookie", cookie)
        if location:
            self.send_header("Location", location)
        self.end_headers()
        self.wfile.write(body)

    def deny(self, code: int, msg: str) -> None:
        self.send(code, Page("", False).render("pop-in", f'<section><pre class="err">{esc(msg)}</pre></section>'))

    def client_ip(self) -> str:
        return self.headers.get("X-Real-IP") or "local"

    def session(self):
        """(token, session) for a signed-in browser, else (None, None)."""
        raw = self.headers.get("Cookie", "")
        tok = next((c.split("=", 1)[1] for c in raw.split("; ") if c.startswith(COOKIE + "=")), "")
        with LOCK:
            s = SESSIONS.get(tok)
            if s and s["exp"] > time.time():
                return tok, s
            SESSIONS.pop(tok, None)
        return None, None

    def gate(self, post: bool):
        """Run the checks every request needs. Returns a Page, or None if it already answered."""
        # DNS-rebinding protection: only answer to our own host name (any port in private mode).
        if urlsplit("//" + self.headers.get("Host", "")).hostname not in Cfg.hosts:
            self.deny(403, "forbidden host")
            return None
        if post:
            origin = self.headers.get("Origin")
            want = f"https://{Cfg.public}" if Cfg.public else None
            bad = (origin != want) if Cfg.public else (
                origin is not None and (not origin.startswith("http://") or urlsplit(origin).hostname not in Cfg.hosts))
            if bad:
                self.deny(403, "forbidden origin")
                return None
        if not Cfg.public:
            return Page(Cfg.csrf, True)
        if Cfg.access_aud and not access_ok(self.headers.get("Cf-Access-Jwt-Assertion", "")):
            self.deny(403, "this dashboard only opens through Cloudflare Access")
            return None
        tok, s = self.session()
        page = Page(s["csrf"] if s else "", bool(s))
        if s is None and urlsplit(self.path).path != "/login":
            self.send(303, b"", location="/login")
            return None
        return page

    def read_body(self, limit: int):
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self.deny(400, "bad content-length")
            return None
        if length < 0 or length > limit:
            self.close_connection = True
            self.deny(413, "request too large")
            return None
        return self.rfile.read(length)

    def do_GET(self) -> None:
        page = self.gate(post=False)
        if page is None:
            return
        url = urlsplit(self.path)
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        if url.path == "/login":
            return self.send(200, page.login()) if not page.signed_in else self.send(303, b"", location="/")
        if url.path == "/":
            return self.send(200, page.home())
        if url.path == "/app":
            name = q.get("name", "")
            if not NAME.fullmatch(name):
                return self.send(400, page.home(error=f"invalid app name: {name!r}"))
            return self.send(200, page.app(name))
        if url.path == "/logs":
            app = q.get("app", "")
            if not NAME.fullmatch(app):
                return self.send(400, page.home(error=f"invalid app name: {app!r}"))
            try:
                lines = max(1, min(int(q.get("lines", "200")), 1000))
            except ValueError:
                lines = 200
            return self.send(200, page.logs(app, lines, q.get("live") == "1"))
        self.deny(404, "not found")

    def do_POST(self) -> None:
        page = self.gate(post=True)
        if page is None:
            return
        route = urlsplit(self.path).path
        if route not in ("/action", "/host", "/login", "/logout"):
            return self.deny(404, "not found")
        body = self.read_body(MAX_UPLOAD if route == "/host" else MAX_BODY)
        if body is None:
            return
        upload = None
        try:
            if route == "/host":
                f, upload = parse_multipart(self.headers.get("Content-Type", ""), body)
            else:
                f = {k: v[0].strip() for k, v in parse_qs(body.decode("utf-8", "replace"), keep_blank_values=True).items()}
        except ValueError as e:
            return self.deny(400, str(e))

        if route == "/login":
            if not Cfg.public:
                return self.send(303, b"", location="/")
            ip = self.client_ip()
            if too_many_fails(ip):
                return self.send(429, page.login("Too many attempts. Try again in 15 minutes."))
            if not password_ok(f.get("password", "")):
                with LOCK:
                    FAILS.setdefault(ip, []).append(time.time())
                time.sleep(1)
                return self.send(401, page.login("Wrong password."))
            tok = secrets.token_urlsafe(32)
            with LOCK:
                SESSIONS[tok] = {"exp": time.time() + SESSION_TTL, "csrf": secrets.token_urlsafe(32)}
            return self.send(303, b"", location="/",
                             cookie=f"{COOKIE}={tok}; Path=/; Max-Age={SESSION_TTL}; Secure; HttpOnly; SameSite=Strict")

        if not page.csrf or not hmac.compare_digest(f.get("csrf", "").encode(), page.csrf.encode()):
            return self.deny(403, "missing or invalid csrf token (reload the page)")
        if route == "/logout":
            tok, _ = self.session()
            with LOCK:
                SESSIONS.pop(tok, None)
            return self.send(303, b"", location="/login",
                             cookie=f"{COOKIE}=; Path=/; Max-Age=0; Secure; HttpOnly; SameSite=Strict")
        app = f.get("app", "")
        back = (lambda **kw: page.app(app, **kw)) if NAME.fullmatch(app) and f.get("action") != "run" else page.home
        try:
            out = do_host(f, upload) if route == "/host" else do_action(f)
            self.send(200, back(output=out))
        except ValueError as e:
            self.send(400, back(error=str(e)))

    def log_message(self, fmt: str, *args) -> None:
        # Request line only (method + path); tokens and passwords travel in bodies/cookies, never logged.
        sys.stderr.write(f"{args[0] if args else ''}\n")


class UnixServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


class TCPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    daemon_threads = True
    allow_reuse_address = True


def main() -> None:
    ap = argparse.ArgumentParser(description="pop-in dashboard")
    ap.add_argument("--public", metavar="HOST", help="serve https://HOST with a password login (pop-in panel on)")
    ap.add_argument("--port", type=int, default=8091, help="public mode: port on 127.0.0.1")
    ap.add_argument("--password-file", default="/etc/pop-in/panel.pass")
    ap.add_argument("--access-team", default="", help="Cloudflare Access team name (optional)")
    ap.add_argument("--access-aud", default="", help="Cloudflare Access application AUD tag (optional)")
    args = ap.parse_args()

    if args.public:
        Cfg.public, Cfg.hosts = args.public, {args.public}
        Cfg.password_file = args.password_file
        Cfg.access_team, Cfg.access_aud = args.access_team, args.access_aud
        if bool(Cfg.access_team) != bool(Cfg.access_aud):
            sys.exit("give both --access-team and --access-aud, or neither")
        if not os.access(Cfg.password_file, os.R_OK):
            sys.exit(f"can't read {Cfg.password_file} (run: sudo pop-in panel password)")
        server = TCPServer(("127.0.0.1", args.port), Handler)
        print(f"pop-in dashboard for https://{Cfg.public} on 127.0.0.1:{args.port}", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
        return

    # Private mode: Unix socket in a 0700 dir, so other local users/containers can't connect.
    os.umask(0o077)
    os.makedirs(os.path.dirname(SOCK), exist_ok=True)
    os.chmod(os.path.dirname(SOCK), 0o700)
    if os.path.exists(SOCK):
        os.unlink(SOCK)  # stale socket from a previous run
    server = UnixServer(SOCK, Handler)
    print(f"pop-in UI listening on {SOCK}\nOpen http://localhost:8090 (Ctrl-C to stop)", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        os.unlink(SOCK)


if __name__ == "__main__":
    main()
