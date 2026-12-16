#!/usr/bin/env python3
"""pop-in MCP server — manage the box from Claude (or any MCP client).

Runs ON the server over stdio, so the client just SSHes in:

    {
      "mcpServers": {
        "pop-in": {
          "command": "ssh",
          "args": ["you@your-server", "python3", "/opt/pop-in/mcp/server.py"]
        }
      }
    }

It only calls the `pop-in` CLI through `sudo -n`, limited by
mcp/sudoers.example. Destructive commands (remove, restore) are
deliberately not exposed: do those by hand.
"""
import os
import re
import secrets
import shutil
import subprocess

from mcp.server.fastmcp import FastMCP

mcp = FastMCP("pop-in")
NAME = re.compile(r"^[a-z][a-z0-9-]{0,40}\Z")
ANSI = re.compile(r"\x1b\[[0-9;]*m")
DB_TYPES = ("postgres", "mysql", "mongo", "redis")
PART = re.compile(r"(?!\.\.?\Z)[A-Za-z0-9._-]{1,100}\Z", re.ASCII)  # no "." or ".."
UPLOADS = os.path.expanduser("~/.pop-in/uploads")


def popin(*args: str, timeout: int = 600) -> str:
    """Run `sudo -n pop-in <args>` and return combined, colour-stripped output."""
    proc = subprocess.run(
        ["sudo", "-n", "/usr/local/bin/pop-in", *args],
        capture_output=True, text=True, timeout=timeout,
    )
    out = ANSI.sub("", (proc.stdout + proc.stderr).strip())
    if proc.returncode != 0:
        return f"[exit {proc.returncode}]\n{out}"
    return out or "ok"


def check_name(value: str, what: str) -> None:
    if not NAME.match(value):
        raise ValueError(f"invalid {what}: {value!r} (lowercase letters, digits, dashes)")


@mcp.tool()
def status() -> str:
    """List every app with running state, memory used and public URL (JSON)."""
    return popin("status", "--json")


@mcp.tool()
def doctor() -> str:
    """Health check: Dokku, Cloudflare Tunnel, Docker, disk, RAM, swap, last backup,
    and reboot safety (tunnel token file, stale nginx config, fsck auto-repair)."""
    return popin("doctor")


@mcp.tool()
def list_modules() -> str:
    """Show available pop-in modules and which are installed."""
    return popin("list")


@mcp.tool()
def add_module(module: str) -> str:
    """Install a pop-in module, e.g. 'homepage' or 'monitor'."""
    check_name(module, "module")
    return popin("add", module)


@mcp.tool()
def run_app(app: str, image: str, port: int, memory: str = "") -> str:
    """Deploy any Docker image as <app>.<domain>.

    port: the port the container listens on. memory: optional cap like '256m'.
    """
    check_name(app, "app name")
    if not re.match(r"^[a-z0-9][\w.\-/:@]*\Z", image, re.ASCII):
        raise ValueError(f"invalid image: {image!r}")
    if memory and not re.match(r"^[0-9]+[kmg]?\Z", memory):
        raise ValueError(f"invalid memory: {memory!r}")
    args = ["run", app, image, str(int(port))] + ([memory] if memory else [])
    return popin(*args)


KEY = re.compile(r"[A-Za-z_][A-Za-z0-9_]{0,100}\Z", re.ASCII)
BRANCH = re.compile(r"[A-Za-z0-9][A-Za-z0-9._/-]{0,100}\Z", re.ASCII)


def host_args(name: str, source: str, database: str, memory: str, dry_run: bool,
              auto_deploy: bool = True, branch: str = "") -> list:
    check_name(name, "name")
    if source and (source.startswith("-") or "\n" in source
                   or (":" in source.split("/")[0] and not source.startswith("https://"))):
        raise ValueError("source must be a path on the server or an https:// link")
    args = ["host", name] + ([source] if source else [])
    if database == "none":
        args.append("--no-db")
    elif database in DB_TYPES:
        args += ["--db", database]
    elif database != "auto":
        raise ValueError(f"database must be auto, none or one of {', '.join(DB_TYPES)}")
    if memory:
        if not re.match(r"^[0-9]+[kmg]?\Z", memory):
            raise ValueError(f"invalid memory: {memory!r}")
        args += ["--memory", memory]
    if branch:
        if not BRANCH.match(branch) or ".." in branch:
            raise ValueError(f"invalid branch: {branch!r}")
        args += ["--branch", branch]
    if not auto_deploy:
        args.append("--no-watch")
    if dry_run:
        args.append("--dry-run")
    return args


@mcp.tool()
def host(name: str, source: str = "", database: str = "auto", memory: str = "",
         dry_run: bool = False, auto_deploy: bool = True, branch: str = "") -> str:
    """Put a website or app online at https://<name>.<domain>. No Docker knowledge needed.

    source: a folder or a .zip/.tar.gz/.html file ON THE SERVER, or an https:// link
    to a public git repo or archive. Leave empty to rebuild an app hosted before.
    It works out what the project is (static site, JS site with a build step, Node.js,
    Python with Flask/FastAPI/Django/Streamlit, own Dockerfile, or another language
    via buildpacks), builds it and deploys it. Databases the code uses are created and
    linked (DATABASE_URL, REDIS_URL, MONGO_URL); a .env file is copied into the app
    settings; files the app writes to /data survive updates.
    database: "auto" (detect), "none", or one of postgres, mysql, mongo, redis.
    dry_run: only report what was detected and the Dockerfile it would use.
    auto_deploy: for git links, deploy every new push to the branch (default on).
    branch: git branch to deploy (default: the repo's default branch).
    After deploying, check the output for settings the app expects and offer to set
    them with set_settings. To host files from the user's computer, use host_files.
    """
    return popin(*host_args(name, source, database, memory, dry_run, auto_deploy, branch), timeout=1800)


@mcp.tool()
def host_files(name: str, files: dict[str, str], database: str = "auto",
               dry_run: bool = False) -> str:
    """Host files you have as text, e.g. a page you just wrote or a small project:
    {"index.html": "<h1>Hi</h1>", "style.css": "...", "app.py": "..."}.

    Keys are relative paths (folders allowed: "static/app.js"). Text only, up to
    500 files and 5 MB in total. Detection, databases and URL work like host().
    Hosting again under the same name replaces the old version.
    """
    if not files or len(files) > 500:
        raise ValueError("give between 1 and 500 files")
    if sum(len(v.encode()) for v in files.values()) > 5 * 1024 * 1024:
        raise ValueError("files are over 5 MB in total; put them on the server and use host()")
    for path in files:
        parts = path.split("/")
        if len(parts) > 10 or not all(PART.match(p) for p in parts):
            raise ValueError(f"invalid file path: {path!r} (relative, letters/digits/._- only)")
    args = host_args(name, "", database, "", dry_run)
    os.makedirs(UPLOADS, mode=0o700, exist_ok=True)
    os.chmod(UPLOADS, 0o700)
    work = os.path.join(UPLOADS, secrets.token_hex(8))
    os.mkdir(work, 0o700)
    try:
        for path, text in files.items():
            dest = os.path.join(work, *path.split("/"))
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            with open(dest, "x", encoding="utf-8") as f:
                f.write(text)
        args.insert(2, work)
        return popin(*args, timeout=1800)
    finally:
        shutil.rmtree(work, ignore_errors=True)


@mcp.tool()
def add_database(app: str, type: str) -> str:
    """Give an existing app a database: postgres, mysql, mongo or redis. Its address
    is set in the app's settings (DATABASE_URL, REDIS_URL or MONGO_URL) and the app
    restarts. Databases are included in nightly backups."""
    check_name(app, "app name")
    if type not in DB_TYPES:
        raise ValueError(f"type must be one of {', '.join(DB_TYPES)}")
    return popin("db", app, type)


@mcp.tool()
def settings(app: str) -> str:
    """An app's settings: names that are set (values are never shown), names the
    app expects but doesn't have ("missing", from its .env.example), and names its
    code may read ("maybe"). JSON."""
    check_name(app, "app name")
    return popin("env", app, "--json")


@mcp.tool()
def set_settings(app: str, values: dict[str, str]) -> str:
    """Set settings or secrets on an app, e.g. {"STRIPE_KEY": "sk_..."}. The app
    restarts with them. Ask the user for secret values; never make them up."""
    check_name(app, "app name")
    if not values or len(values) > 50:
        raise ValueError("give between 1 and 50 settings")
    pairs = []
    for k, v in values.items():
        if not KEY.match(k) or k.startswith("DOKKU_"):
            raise ValueError(f"invalid setting name: {k!r}")
        if "\n" in v or "\r" in v:
            raise ValueError(f"{k}: values can't contain line breaks")
        pairs.append(f"{k}={v}")
    return popin("env", app, "set", *pairs)


@mcp.tool()
def remove_setting(app: str, key: str) -> str:
    """Remove one setting from an app (it restarts)."""
    check_name(app, "app name")
    if not KEY.match(key):
        raise ValueError(f"invalid setting name: {key!r}")
    return popin("env", app, "unset", key)


@mcp.tool()
def rollback(app: str) -> str:
    """Put the version before the last deploy of a hosted app back online. Running it
    again undoes it. Use when a deploy broke the app."""
    check_name(app, "app name")
    return popin("rollback", app, timeout=1800)


@mcp.tool()
def auto_deploy_log(app: str) -> str:
    """Output of the last automatic deploy of a git app (why a push failed)."""
    check_name(app, "app name")
    return popin("watch-log", app)


@mcp.tool()
def stop_auto_deploy(app: str) -> str:
    """Stop deploying new pushes of a git app. The running version stays online."""
    check_name(app, "app name")
    return popin("unwatch", app)


@mcp.tool()
def logs(app: str, lines: int = 100) -> str:
    """Recent logs for an app."""
    check_name(app, "app name")
    return popin("logs", app, str(max(1, min(int(lines), 1000))), timeout=60)


@mcp.tool()
def link(name: str, url: str) -> str:
    """Add a dashboard tile for something that isn't a Dokku app."""
    check_name(name, "name")
    if not re.match(r"^https?://\S+\Z", url):
        raise ValueError("url must start with http:// or https://")
    return popin("link", name, url)


@mcp.tool()
def backup() -> str:
    """Take a backup right now."""
    return popin("backup")


@mcp.tool()
def fix_proxy() -> str:
    """Rebuild Dokku's nginx config for all apps. Use when apps return 502 after a
    reboot or power cut (nginx still points at old container IPs)."""
    return popin("fix-proxy")


if __name__ == "__main__":
    mcp.run()
