<div align="center">

<img src=".github/assets/banner.svg" alt="pop-in: host anything from an old laptop" width="100%">

<h1>pop-in</h1>

<p><b>Your own hosting platform, on an old laptop.</b><br>
Drop in a zip, paste a GitHub link, or ask Claude. It's live at <code>https://anything.your-domain</code> in minutes.<br>
No Docker knowledge, no port forwarding, no monthly bill.</p>

[![Dokku](https://img.shields.io/badge/built_on-Dokku-e8c547?style=for-the-badge&labelColor=1f1d18)](https://dokku.com)
[![Cloudflare Tunnel](https://img.shields.io/badge/Cloudflare_Tunnel-F38020?style=for-the-badge&logo=cloudflare&logoColor=white)](docs/cloudflare.md)
[![MCP](https://img.shields.io/badge/MCP-ready-1f1d18?style=for-the-badge&logo=anthropic&logoColor=e8c547)](#deploy-by-talking-to-claude)
[![License](https://img.shields.io/badge/license-MIT-e8c547?style=for-the-badge&labelColor=1f1d18)](LICENSE)

[Setup guide](docs/setup.md) · [Host anything](#host-anything) · [Dashboard](#the-dashboard) · [Claude](#deploy-by-talking-to-claude) · [Install](#installation) · [Commands](#commands) · [Limitations](#limitations)

</div>

<br>

<table>
  <tr>
    <td width="33%" valign="top"><b>Host anything</b><br>Static sites, React/Vite builds, Node, Python, Dockerfiles. pop-in works out what it is and builds it.</td>
    <td width="33%" valign="top"><b>Push to deploy</b><br>Connect a GitHub repo once. Every push goes live in about two minutes. A bad push? One click rolls it back.</td>
    <td width="33%" valign="top"><b>Databases included</b><br>Postgres, MySQL, MongoDB or Redis, created and connected when your code needs one, and backed up every night.</td>
  </tr>
  <tr>
    <td valign="top"><b>A dashboard on your phone</b><br><code>panel.your-domain</code>: CPU, memory, disk, apps, live logs, settings and secrets, behind a password.</td>
    <td valign="top"><b>Deploy by talking</b><br>"Put this page online at cv.my-domain." Claude builds it and ships it over MCP.</td>
    <td valign="top"><b>No open ports</b><br>A Cloudflare Tunnel works behind CGNAT, hostel Wi-Fi and routers you don't control. Survives power cuts.</td>
  </tr>
</table>

```bash
sudo pop-in host todo https://github.com/you/todo-app    # live at https://todo.your-domain, redeploys on every push
sudo pop-in host cv resume.html                          # one HTML file
sudo pop-in host shop ./shop                             # a folder: Node + Postgres, set up for you
```

## Why pop-in

Hosting platforms make deploying easy, then charge per project and cap your memory. Self-hosting is free,
but you end up writing Dockerfiles, opening ports and wiring databases by hand. pop-in gives you the easy
part on hardware you already own. An old laptop with 8 GB of RAM and a spinning hard drive is enough to
run a dozen side projects.

```
            Internet
               │  https://anything.your-domain
        ┌──────▼──────┐
        │  Cloudflare │  TLS, DNS, optional Access login
        └──────▲──────┘
               │  outbound tunnel (no open ports, works behind CGNAT)
   ┌───────────┴───────────────────────────────┐
   │  your old laptop                          │
   │  cloudflared → nginx → your apps          │
   │  pop-in: host · auto-deploy · databases   │
   │          · dashboard · backups · MCP      │
   └───────────────────────────────────────────┘
```

Under the hood, pop-in is a small layer of bash on top of [Dokku](https://dokku.com). Every app is a
normal Dokku app, so if you uninstall pop-in, your apps keep running.

## Host anything

Give `pop-in host` a name and the thing you want online: a folder, a `.zip` / `.tar.gz`, one `.html`
file, or a public git repo. It works out what the project is:

| It finds                                         | It runs                                                      |
|--------------------------------------------------|--------------------------------------------------------------|
| `index.html` (also in `public/`, `docs/`, `dist/`...) | a static site on nginx (dotfiles like `.env` are never served) |
| `package.json` with a `build` script, no `start` | the build (Vite, React, Astro, Lovable exports...), then serves the output |
| `package.json` with `start`, or a `server.js`    | a Node.js app (npm, yarn or pnpm)                            |
| `requirements.txt` / `pyproject.toml` / `Pipfile` | Python: Flask, FastAPI, Django and Streamlit start on their own, others run `app.py`/`main.py` |
| a `Dockerfile`                                   | your Dockerfile, on the port in its `EXPOSE`                 |
| a `Procfile`, `go.mod`, `Gemfile`, PHP...        | Dokku's buildpacks                                           |

It also takes care of what usually goes wrong:

- **Push to deploy.** For a git link, pop-in checks the branch every two minutes and deploys new commits.
  If a build fails, the running version stays up. You can see why with `pop-in watch-log <name>`. Pick a
  branch with `--branch`, or turn auto-deploy off with `--no-watch`.
- **Rollback.** `pop-in rollback <name>` puts the version before the last deploy back online. Run it
  again to undo.
- **Databases.** If the code uses Postgres, MySQL, MongoDB or Redis (spotted from its dependencies), pop-in
  creates one and sets `DATABASE_URL`, `MONGO_URL` or `REDIS_URL`. Choose one yourself with `--db postgres`,
  or turn this off with `--no-db`.
- **Settings and secrets.** A `.env` file is copied into the app's settings. If the project has a
  `.env.example`, pop-in tells you which settings are still missing. Set them with `pop-in env <app> set
  KEY=value` or on the dashboard.
- **Files.** Anything the app writes to `/data` (also in `$DATA_DIR`) is kept across updates and backed up.
- **Ports.** Apps that read `$PORT` get one. If the port is hard-coded, like `listen(3000)`, pop-in uses that one.

To see what pop-in would do without deploying anything, add `--dry-run`. pop-in reads the source as the
user who ran `sudo`, so it can't publish files that user can't open.

## The dashboard

```bash
sudo pop-in panel on        # asks for a password, then: https://panel.your-domain
```

It works on a phone and shows CPU, memory, disk and uptime, every app with its status, deploys and
missing settings, and live logs. From it you can put new things online (paste a link or upload a zip),
redeploy, roll back, set secrets, add databases, install modules and run backups. Removing apps and
restoring backups stay on the command line, on purpose.

The dashboard runs as its own unprivileged user and can only run the pop-in commands listed in its
sudoers file. Logins are rate-limited. For a second lock, put `panel.your-domain` behind
[Cloudflare Access](docs/cloudflare.md#protecting-the-dashboard): pop-in then checks Cloudflare's signed
token on every request as well as your password. You can also skip the public panel and open the same
UI privately [over SSH](docs/setup.md#9-dashboard).

## Deploy by talking to Claude

Connect Claude (or any MCP client) over SSH and tell it what you want online:

> "Make me a landing page for my bakery and put it online at bakery.my-domain."
> "Deploy github.com/me/api, it needs my Stripe key."
> "The last push broke the shop. Roll it back and show me the deploy log."

On the server, run `sudo pip install --break-system-packages -r mcp/requirements.txt`, then install
[`mcp/sudoers.example`](mcp/sudoers.example). In your MCP client:

```json
{
  "mcpServers": {
    "pop-in": {
      "command": "ssh",
      "args": ["you@your-server", "python3", "/opt/pop-in/mcp/server.py"]
    }
  }
}
```

Tools: `host`, `host_files` (publish files Claude wrote or has on your computer), `settings`,
`set_settings`, `remove_setting`, `rollback`, `auto_deploy_log`, `stop_auto_deploy`, `add_database`,
`status`, `doctor`, `logs`, `list_modules`, `add_module`, `run_app`, `link`, `backup`, `fix_proxy`.
Destructive actions (unhost, remove, restore) are left out on purpose.

## Installation

**New to this? Follow the [setup guide](docs/setup.md).** It goes from a blank laptop to a working,
locked-down box, step by step.

You need Ubuntu 22.04/24.04 or Debian (Pop!_OS works), and a domain on Cloudflare. First do the one-time
[Cloudflare setup](docs/cloudflare.md). It takes about five minutes, and you never touch Cloudflare again
when you add apps. Then:

```bash
git clone https://github.com/pop-in-server/pop-in.git && cd pop-in
sudo mkdir -p /etc/pop-in
sudo cp pop-in.conf.example /etc/pop-in/pop-in.conf
sudo nano /etc/pop-in/pop-in.conf      # DOMAIN + CF_TUNNEL_TOKEN
sudo ./install.sh
sudo pop-in panel on                   # optional: the dashboard
```

The install script can be re-run safely: every step checks before it changes anything.

> [!IMPORTANT]
> Everything under `*.your-domain` is **public** unless you protect it. Put admin pages (`monitor`,
> `n8n`, the Homepage dashboard) behind a [Cloudflare Access](docs/cloudflare.md#protecting-private-apps)
> policy. nginx listens on loopback only, so nobody on your LAN can get around Access.

> [!TIP]
> Before you leave the box alone, test a power cut: `sudo reboot`, wait about five minutes, then check
> that `sudo pop-in doctor` is all green. [After a power cut](docs/power-loss.md) explains what can break.

## Commands

```bash
pop-in host <name> <folder|zip|html|git link>   # put it online (git links auto-deploy)
pop-in host <name>                    # rebuild from the saved copy
pop-in rollback <name>                # back to the previous version
pop-in env <app> [set K=V | unset K]  # settings and secrets
pop-in db <app> postgres              # add a database (postgres, mysql, mongo, redis)
pop-in watch-log <name> / unwatch <name>
pop-in unhost <name>                  # take it offline (asks first)
pop-in panel on|off|password          # the dashboard
pop-in status                         # apps, memory, URLs
pop-in add monitor                    # install a module
pop-in run uptime louislam/uptime-kuma:1 3001 256m   # any Docker image
pop-in link mcpanel https://mcpanel.your-domain      # dashboard tile for something outside Dokku
pop-in doctor                         # health check (incl. reboot safety)
pop-in fix-proxy                      # apps 502 after a reboot? rebuild nginx config
pop-in backup / restore <file>
```

Regular Dokku keeps working too: `git push dokku main` still deploys, and `pop-in sync` puts the app on
the Homepage dashboard.

## Modules

One-command extras, with settings in `/etc/pop-in/pop-in.conf` (all optional):

| Module      | URL                                      | What                                                                 |
|-------------|------------------------------------------|----------------------------------------------------------------------|
| `homepage`  | `homepage.your-domain`                   | [Homepage](https://gethomepage.dev) dashboard, tiles generated from your apps |
| `monitor`   | `monitor.your-domain`                    | Live CPU/RAM/disk/container usage (Glances)                          |
| `n8n`       | `n8n.your-domain`                        | [n8n](https://n8n.io) workflow automation; encryption key kept across re-installs |
| `minecraft` | `<box-ip>:25565`, or a playit.gg address | Paper server (any type/version), optional [playit.gg](https://playit.gg) tunnel, world in nightly backups |

```bash
sudo pop-in add n8n          # then open https://n8n.your-domain and create the owner account
sudo pop-in add minecraft    # 2G Paper server on :25565
```

Minecraft needs raw TCP, which the Cloudflare Tunnel doesn't carry, so it runs as a plain Docker
container. For friends outside your Wi-Fi, put a playit.gg agent key in `PLAYIT_SECRET_KEY` and re-run
`pop-in add minecraft`. To write your own module, copy [`modules/_template`](modules/_template/module.sh):
it's one bash file with `module_install` and `module_remove`.

## How pop-in compares

|                         | Hosting platforms           | Coolify / Dokploy / CapRover | pop-in                          |
|-------------------------|-----------------------------|------------------------------|---------------------------------|
| Runs on                 | their servers               | a server you set up          | the old laptop in your drawer   |
| Cost                    | per project, per month      | free                         | free                            |
| Works without open ports | yes                        | needs ports or extra setup   | yes, built in (Cloudflare Tunnel) |
| Deploy without a Dockerfile | yes                     | yes                          | yes                             |
| Built for weak hardware and power cuts | n/a          | no                           | yes                             |
| What it is              | a service                   | a platform with its own UI stack | bash you can read in one sitting |

## What pop-in changes on your system

<details>
<summary>Everything the installer touches (click to expand)</summary>

<br>

- Installs Dokku and cloudflared (from their official sources)
- Adds a swapfile if you have none, sets `vm.swappiness=10`, caps journald at 200 MB
- Sets Docker log rotation **only if** `/etc/docker/daemon.json` doesn't exist
- Stops laptop lid-close from suspending
- Stores the tunnel token in `/etc/cloudflared/token` (root only) and runs cloudflared from it on boot
- Power-loss recovery: a boot service that rebuilds Dokku's nginx config once apps have restarted, and
  `fsck.repair=yes` so a disk check never waits at a prompt. See [docs/power-loss.md](docs/power-loss.md)
- Nightly cron backup to `/var/backups/pop-in` (keeps 7), including database dumps
- nginx listens on loopback only, so the LAN can't bypass Cloudflare Access
- The first git-linked app adds a `pop-in-watch` systemd timer (checks repos every 2 minutes)
- `pop-in panel on` adds a `pop-in-panel` system user and service, a sudoers file limited to pop-in
  commands, and an nginx site for `panel.your-domain`. `pop-in panel off` removes them.

</details>

## Limitations

- One box. There is no multi-node setup.
- Auto-deploy works with public repos. For a private repo, use a link with a read-only token
  (`https://<token>@github.com/you/repo`). pop-in keeps it in a root-only file and hides it in output.
- Backups stay on the same disk and are not encrypted. Copy them somewhere else yourself.
- `restore` redeploys apps made with `pop-in host` or deployed from an image. Git-pushed apps have to be
  pushed again.
- `docker-compose` projects aren't supported: give them a Dockerfile or split them into separate apps.
- Apps are only reachable over HTTP(S) through the tunnel. Raw TCP (like Minecraft) needs playit.gg or
  your LAN.

## Contributing

Issues and pull requests are welcome. The easiest way in is a new module: copy
[`modules/_template`](modules/_template/module.sh) and open a PR. [CONTRIBUTING.md](CONTRIBUTING.md)
covers testing and commit style, and [CHANGELOG.md](CHANGELOG.md) lists what changed. Report security
issues privately, as [SECURITY.md](SECURITY.md) describes.

## Help

Start with `sudo pop-in doctor`, then the [setup guide](docs/setup.md), [After a power cut](docs/power-loss.md)
and [Cloudflare setup](docs/cloudflare.md). For a bug or a question the docs don't answer,
[open an issue](https://github.com/pop-in-server/pop-in/issues).

## License

MIT. Built on [Dokku](https://github.com/dokku/dokku) (MIT). See [NOTICE](NOTICE).

---

<div align="center"><sub>Made for old laptops that deserve a second life.</sub></div>
