# Changelog

All notable changes to this project. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Security
- CLI validates module, app and link names, so `sudo pop-in add|link` can no longer reach outside
  pop-in's directories (root code execution / file write).
- `pop-in run` refuses to redeploy module apps or apps with custom docker-options (e.g. `monitor`,
  which has the Docker socket).
- Link URLs must be plain `http(s)://` and are quoted in the dashboard config (no `javascript:` or YAML
  injection).
- nginx listens on loopback only, so the LAN can't bypass Cloudflare Access.
- Minecraft binds to loopback when a playit.gg agent is used.
- `restore` keeps env values intact and skips mounts outside Dokku storage.
- Backups are written with umask 077.
- `pop-in logs` validates the app name; the MCP server's input checks reject trailing newlines,
  non-ASCII digits and images starting with `-`.

### Changed
- `mcp/requirements.txt` pins `mcp<2`, because mcp 2.x renamed `FastMCP` and the server crashed on start.
- `monitor` is no longer in the default `MODULES`.
- `mcp/sudoers.example` uses a `YOUR_USER` placeholder.

### Added
- Push to deploy: git links are checked every 2 minutes (`pop-in-watch` timer) and new commits deploy
  by themselves. A failed build keeps the old version running. `--branch`, `--no-watch`,
  `pop-in unwatch`, `pop-in watch-log`.
- `pop-in rollback <name>`: back to the version before the last deploy (and again to undo).
- `pop-in env <app>`: list, set and remove settings and secrets. Settings the app expects
  (`.env.example`) and names the code reads are reported after each deploy.
- `pop-in panel on|off|password`: the dashboard at `https://panel.<domain>`, with a password login,
  rate limiting and optional Cloudflare Access token checks. It runs as its own unprivileged user.
- Dashboard: system stats, app pages with live logs, redeploy, rollback, settings and databases, and
  a mobile layout.
- MCP tools `settings`, `set_settings`, `remove_setting`, `rollback`, `auto_deploy_log`,
  `stop_auto_deploy`. `host` takes `auto_deploy` and `branch`.
- README, banner and product brief reworked around "host anything from an old laptop".
- `pop-in host <name> <folder|file|link>`: puts a static site, JS site, Node.js or Python app, Dockerfile
  project or buildpack app online without the user writing a Dockerfile. Creates and links the database
  the code uses, copies `.env` into the app settings, keeps `/data` across updates and saves the source
  for rebuilds. Also `pop-in unhost` and `pop-in db <app> <type>`.
- MCP tools `host`, `host_files` and `add_database`, and a "Put something online" form in the web UI.
- Nightly backups dump Postgres/MySQL/Mongo/Redis databases. `restore` imports them and rebuilds hosted
  apps.
- Setup guide, contributing guide, security policy, issue/PR templates and CI (shellcheck).
- README banner and new layout.
- Web UI (`ui/server.py`): standard-library Python, on a private Unix socket, opened through an SSH
  forward. Same actions as the MCP server.

## [0.1.0]

### Added
- Installer: Dokku, Cloudflare Tunnel wildcard, low-spec tuning, nightly backups, power-loss recovery.
- `pop-in` CLI: status, list, add/remove, run, link/unlink, sync, logs, backup/restore, doctor, fix-proxy.
- Modules: homepage, monitor, n8n, minecraft.
- MCP server for managing the box from Claude.
