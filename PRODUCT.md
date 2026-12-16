# Product

<!-- impeccable:product-schema 1 -->

## Platform

web

## Stack

Showcase page: delegated. Chosen: one static HTML/CSS page in `site/`, no build step and no dependencies,
published with GitHub Pages. It matches a project that is a few bash scripts and a small Python file.
The product itself is bash (CLI, installer, modules) plus standard-library Python (`mcp/server.py`,
`ui/server.py`).

## Users

Students, indie hackers and tinkerers with side projects and an old laptop or PC (8 GB RAM, a spinning
hard drive is fine). They want their projects online the way hosting platforms make it feel (paste a
GitHub link, get a URL, push to update) without paying per project. Many are on networks where they
**can't** open ports: CGNAT, hostel or university Wi-Fi, a router they don't control. They set the box
up once, then manage it from anywhere: the dashboard on their phone, the CLI over SSH, or by talking to
Claude over MCP. Many don't know Docker and shouldn't have to.

## Product Purpose

pop-in is your own hosting platform on an old laptop. Give it a GitHub link, a folder, a zip or an HTML
file, and it works out what the project is, builds it, adds the database it needs and puts it at
`https://<name>.your-domain`. Git apps redeploy on every push, a bad deploy rolls back in one click, and
secrets are set from the dashboard. Underneath it is an opinionated layer on top of Dokku, with a
Cloudflare Tunnel for traffic, nightly backups, tuning for weak hardware and recovery after power cuts.
Success means: someone who has never written a Dockerfile puts a project online in under five minutes,
and the box keeps serving it through pushes, reboots and power cuts with nobody at it.

## Positioning

- One line: **host anything from your old laptop.** Drop in a zip, paste a GitHub link, or ask Claude.
- Against hosting platforms: the same feel (push to deploy, databases, dashboard, rollback) on hardware
  you own, with no per-project price and no memory cap but your own.
- Against self-hosting panels (Coolify, Dokploy, CapRover): made for weak hardware and networks you
  can't open, survives power cuts, and stays small bash you can read in one sitting.
- No open ports: cloudflared makes an outbound connection, so it works behind CGNAT. The home IP is
  never published.
- Every app stays a normal Dokku app. Uninstalling pop-in leaves the apps running.
- Agent-native: Claude can build and deploy over MCP ("put this page online at cv.my-domain").
