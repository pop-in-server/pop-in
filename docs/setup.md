# Setup guide

From a blank old laptop to `https://homepage.your-domain`, about 30–45 minutes.
Every step after the OS install can be re-run safely.

**Contents:** [What you need](#what-you-need) · [1. Prepare the machine](#1-prepare-the-machine) ·
[2. Cloudflare](#2-cloudflare) · [3. Configure](#3-configure) · [4. Install](#4-install) ·
[5. Check it](#5-check-it) · [6. Lock it down](#6-lock-it-down) · [7. Deploy your first app](#7-deploy-your-first-app) ·
[8. Connect Claude (optional)](#8-connect-claude-optional) · [9. Web UI (optional)](#9-web-ui-optional) · [Upgrading](#upgrading) · [Uninstalling](#uninstalling)

## What you need

| | Minimum | Notes |
|---|---|---|
| Machine | 64-bit, 4 GB RAM | 8 GB is comfortable. A spinning hard drive is fine. |
| OS | Ubuntu 22.04/24.04 or Debian | Pop!_OS works. A fresh install is easiest. |
| Disk | 20 GB free | pop-in adds a 4 GB swapfile if you have no swap. |
| Network | Any outbound internet | No port forwarding, no static IP. CGNAT is fine. |
| Domain | One domain on Cloudflare | The free plan is enough. |

## 1. Prepare the machine

1. **Install the OS.** Use a server or minimal install and create a normal user with `sudo`.
2. **Turn on SSH** so you never need a monitor again:
   ```bash
   sudo apt update && sudo apt install -y openssh-server git curl
   ```
3. **BIOS: power recovery.** Set *AC Power Recovery* (sometimes *Restore on AC power loss*) to **On**,
   so the box turns itself back on after a power cut.
4. **Router: fixed IP.** Reserve an IP for the box (DHCP reservation) so `ssh you@box` keeps working.
   If you can't touch the router, install [Tailscale](https://tailscale.com) instead.
5. **Laptops:** leave the charger plugged in. pop-in stops lid-close from suspending the machine.

## 2. Cloudflare

Follow [Cloudflare setup](cloudflare.md). By the end you have:

- a tunnel, and its **token** (a long string starting with `eyJ`)
- a public hostname `*.your-domain → http://localhost:80` on that tunnel
- a proxied wildcard `CNAME *` record

## 3. Configure

On the box:

```bash
git clone https://github.com/pop-in-server/pop-in.git && cd pop-in
sudo mkdir -p /etc/pop-in
sudo cp pop-in.conf.example /etc/pop-in/pop-in.conf
sudo nano /etc/pop-in/pop-in.conf
```

Set the two required values:

```bash
DOMAIN="your-domain.com"
CF_TUNNEL_TOKEN="eyJ..."
```

Everything else has a working default. The ones you might change now:

| Setting | Default | What it does |
|---|---|---|
| `MODULES` | `homepage` | Modules installed with pop-in. Add `monitor`, `n8n` or `minecraft` here, or later with `pop-in add`. |
| `DEFAULT_MEMORY_LIMIT` | `512m` | Memory cap for each app you deploy. |
| `SWAP_SIZE` | `4G` | Only used if the box has no swap yet. |
| `BACKUP_HOUR` / `BACKUP_KEEP` | `3` / `7` | Nightly backup time and how many to keep. |
| `BOOT_PROXY_DELAY` | `180` | Seconds after boot before nginx is rebuilt. Raise it on a very slow disk. |

The file holds secrets. The installer makes it readable by root only.

## 4. Install

```bash
sudo ./install.sh
```

It runs seven steps and prints a ✓ for each:

1. copies pop-in to `/opt/pop-in` and puts `pop-in` on your PATH
2. low-spec tuning (swap, journald cap, Docker log rotation, lid switch)
3. installs Dokku (skipped if present) and sets nginx to listen on loopback only
4. installs cloudflared and starts the tunnel from `/etc/cloudflared/token`
5. adds the nightly backup cron job
6. power-loss recovery (post-boot nginx rebuild, `fsck.repair=yes`)
7. installs the modules from `MODULES`

The Dokku install is the slow part: 5–15 minutes on an old machine.

## 5. Check it

```bash
sudo pop-in doctor
```

Everything should be ✓. Then open `https://homepage.your-domain` from your phone on mobile data,
which proves the box is reachable from outside your network.

Now **test a power cut** before you rely on it:

```bash
sudo reboot
```

Wait about five minutes without touching the box, then check that the dashboard loads and
`sudo pop-in doctor` is green again. If not, see [After a power cut](power-loss.md).

## 6. Lock it down

Everything under `*.your-domain` is public. Before you add anything private:

1. In Cloudflare Zero Trust → **Access → Applications**, add a *Self-hosted* application.
2. Use `homepage.your-domain` (and later `monitor`, `n8n`, …) as the domain.
3. Add a policy: **Allow**, *Emails*, your address. Login is a one-time code sent by email.

If you install `n8n`, open it and create the owner account **straight away**: until you do, anyone who
finds the URL can claim it.

## 7. Put your first app online

Give pop-in a name and a GitHub link, a folder, a zip or an HTML file:

```bash
sudo pop-in host hello https://github.com/you/your-project
```

pop-in works out what the project is, builds it, adds a database if the code uses one, and puts it at
`https://hello.your-domain`. Every push to the repo goes live within about two minutes. If it prints
settings the app still needs, set them:

```bash
sudo pop-in env hello set API_KEY=...
```

A push broke something? `sudo pop-in rollback hello`. Have a ready-made Docker image instead?
`sudo pop-in run uptime louislam/uptime-kuma:1 3001 256m` (name, image, the port it listens on, memory).
Plain Dokku works too: `git push dokku main`, then `sudo pop-in sync` to put it on the Homepage dashboard.

## 8. Connect Claude (optional)

On the box:

```bash
sudo pip install --break-system-packages -r /opt/pop-in/mcp/requirements.txt
sudo cp /opt/pop-in/mcp/sudoers.example /tmp/pop-in-mcp
sudo sed -i "s/YOUR_USER/$USER/" /tmp/pop-in-mcp
sudo visudo -cf /tmp/pop-in-mcp && sudo install -m 440 /tmp/pop-in-mcp /etc/sudoers.d/pop-in-mcp
```

On your computer, make sure `ssh you@box` works **without a password prompt** (use an SSH key), then
add this to your MCP client config:

```json
{
  "mcpServers": {
    "pop-in": {
      "command": "ssh",
      "args": ["you@box", "python3", "/opt/pop-in/mcp/server.py"]
    }
  }
}
```

Ask Claude "what's running on my box?" to check it works.

## 9. Dashboard

The easy way is a dashboard at `https://panel.your-domain`, protected by a password:

```bash
sudo pop-in panel on          # asks for a password (at least 10 characters)
sudo pop-in panel password    # change it later (signs everyone out)
sudo pop-in panel off         # take it down
```

It works on a phone: app status, live logs, putting new things online, redeploy and rollback, settings
and secrets, databases, modules and backups. For a second lock, put it behind Cloudflare Access too
(see [Protecting the dashboard](cloudflare.md#protecting-the-dashboard)).

### Private, over SSH (no public page)

The same UI can run only while you're connected, with SSH as the login. It needs the sudoers file from
step 8. If you skipped step 8, run only the sudoers lines (the `pip` line is only for Claude):

```bash
sudo cp /opt/pop-in/mcp/sudoers.example /tmp/pop-in-mcp
sudo sed -i "s/YOUR_USER/$USER/" /tmp/pop-in-mcp
sudo visudo -cf /tmp/pop-in-mcp && sudo install -m 440 /tmp/pop-in-mcp /etc/sudoers.d/pop-in-mcp
```

On your computer (replace `/home/you` with your home directory on the box):

```bash
ssh -t -L 8090:/home/you/.pop-in/ui.sock you@box python3 /opt/pop-in/ui/server.py
```

Open http://localhost:8090. It listens on a Unix socket only you can open, never on the network.
Press Ctrl-C to stop it.

## Upgrading

```bash
cd ~/pop-in && git pull && sudo ./install.sh
```

The installer copies the new version to `/opt/pop-in` and re-applies each step. Apps, data and config
are kept.

## Uninstalling

Your Dokku apps keep running without pop-in. To remove pop-in itself:

```bash
sudo systemctl disable --now pop-in-proxy-fix
sudo rm -f /etc/systemd/system/pop-in-proxy-fix.service /etc/cron.d/pop-in-backup \
  /usr/local/bin/pop-in /etc/sudoers.d/pop-in-mcp \
  /etc/sysctl.d/90-pop-in.conf /etc/systemd/journald.conf.d/pop-in.conf \
  /etc/systemd/logind.conf.d/pop-in.conf
sudo rm -rf /opt/pop-in /var/lib/pop-in
```

This leaves Dokku, cloudflared, the swapfile, your config in `/etc/pop-in` and your backups in
`/var/backups/pop-in`. Remove those by hand if you want them gone.
