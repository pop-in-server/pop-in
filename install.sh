#!/usr/bin/env bash
# pop-in installer: old laptop -> home cloud behind a Cloudflare Tunnel.
#
#   git clone https://github.com/pop-in-server/pop-in.git && cd pop-in
#   sudo mkdir -p /etc/pop-in && sudo cp pop-in.conf.example /etc/pop-in/pop-in.conf
#   sudo nano /etc/pop-in/pop-in.conf
#   sudo ./install.sh
#
# Safe to re-run: every step checks before changing anything.
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SRC/lib/common.sh"

require_root
load_config
chmod 600 "$POPIN_CONF"   # holds the tunnel token and other secrets

log "1/7 copying pop-in to $POPIN_ROOT"
if [[ "$SRC" != "$POPIN_ROOT" ]]; then
  mkdir -p "$POPIN_ROOT"
  cp -a "$SRC/." "$POPIN_ROOT/"
fi
ln -sf "$POPIN_ROOT/cli/pop-in" /usr/local/bin/pop-in
ok "pop-in CLI on PATH"

log "2/7 low-spec tuning"
bash "$POPIN_ROOT/tuning/lowspec.sh"

log "3/7 Dokku"
if command -v dokku &>/dev/null; then
  ok "Dokku already installed ($(dokku version))"
else
  tmp="$(mktemp -d)"
  if [[ -n "${DOKKU_TAG:-}" ]]; then
    url="https://dokku.com/install/$DOKKU_TAG/bootstrap.sh"
  else
    url="https://dokku.com/bootstrap.sh"
  fi
  wget -qO "$tmp/bootstrap.sh" "$url"
  DOKKU_TAG="${DOKKU_TAG:-}" bash "$tmp/bootstrap.sh"
  rm -rf "$tmp"
  ok "Dokku installed"
fi
dokku domains:set-global "$DOMAIN" >/dev/null
ok "global domain: $DOMAIN"
# The tunnel terminates TLS at Cloudflare, so Dokku only serves plain HTTP on :80.
# Loopback only: cloudflared connects locally, and the LAN must not bypass Cloudflare Access.
dokku nginx:set --global bind-address-ipv4 127.0.0.1 >/dev/null
dokku nginx:set --global bind-address-ipv6 ::1 >/dev/null
dokku proxy:build-config --all >/dev/null 2>&1 || true
ok "nginx listens on loopback only"

log "4/7 Cloudflare Tunnel"
bash "$POPIN_ROOT/tunnel/setup.sh"

log "5/7 backups"
bash "$POPIN_ROOT/backups/install-cron.sh"

log "6/7 power-loss recovery"
bash "$POPIN_ROOT/resilience/boot.sh"

log "7/7 modules: ${MODULES:-none}"
for m in ${MODULES:-}; do
  pop-in add "$m"
done

echo
ok "done. Put something online: sudo pop-in host <name> <github link|folder|zip>"
echo "   Next: sudo pop-in panel on (dashboard)   |   pop-in doctor   |   pop-in status"
