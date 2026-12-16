#!/usr/bin/env bash
# `pop-in panel`: the web UI (ui/server.py) as a dashboard at https://panel.$DOMAIN.
#
#   browser -> Cloudflare (optional Access) -> tunnel -> nginx :80 (panel.$DOMAIN)
#           -> ui/server.py on 127.0.0.1:$PANEL_PORT, as the unprivileged user pop-in-panel,
#              password login, calling `sudo -n pop-in` for the allowed commands only.

PANEL_USER=pop-in-panel
PANEL_PASS_FILE=/etc/pop-in/panel.pass
PANEL_UNIT=/etc/systemd/system/pop-in-panel.service
PANEL_NGINX=/etc/nginx/conf.d/pop-in-panel.conf
PANEL_SUDOERS=/etc/sudoers.d/pop-in-panel
# What the dashboard may run as root. Same list as mcp/sudoers.example.
PANEL_COMMANDS="status *, doctor, list, add *, run *, host *, db *, env *, rollback *, unwatch *, watch-log *, logs *, link *, backup, fix-proxy"

panel_settings() {
  PANEL_NAME="${PANEL_NAME:-panel}"
  PANEL_PORT="${PANEL_PORT:-8091}"
  valid_name "$PANEL_NAME"
  [[ "$PANEL_PORT" =~ ^[0-9]{2,5}$ ]] || die "PANEL_PORT must be a port number"
  PANEL_HOST="$PANEL_NAME.$DOMAIN"
}

panel_set_password() {
  local pw pw2
  if [[ -t 0 ]]; then
    read -r -s -p "Dashboard password (at least 10 characters): " pw; echo
    read -r -s -p "Again: " pw2; echo
    [[ "$pw" == "$pw2" ]] || die "passwords don't match"
  else
    IFS= read -r pw   # from a pipe: echo 'pw' | sudo pop-in panel password
  fi
  [[ ${#pw} -ge 10 ]] || die "use at least 10 characters"
  umask 027
  PW="$pw" python3 -I -c '
import hashlib, os, secrets
salt = secrets.token_bytes(16)
h = hashlib.scrypt(os.environ["PW"].encode(), salt=salt, n=2**15, r=8, p=1, maxmem=64 * 1024 * 1024)
print(f"scrypt$32768$8$1${salt.hex()}${h.hex()}")' > "$PANEL_PASS_FILE.tmp"
  chown "root:$PANEL_USER" "$PANEL_PASS_FILE.tmp"; chmod 640 "$PANEL_PASS_FILE.tmp"
  mv "$PANEL_PASS_FILE.tmp" "$PANEL_PASS_FILE"
  ok "dashboard password saved"
}

panel_on() {
  require_root; load_config; panel_settings
  app_exists "$PANEL_NAME" && die "an app is already called '$PANEL_NAME' — set PANEL_NAME in $POPIN_CONF"
  command -v nginx &>/dev/null || die "nginx not found (is Dokku installed?)"

  id "$PANEL_USER" &>/dev/null || useradd --system --create-home --home-dir "/var/lib/$PANEL_USER" \
    --shell /usr/sbin/nologin "$PANEL_USER"
  [[ -s "$PANEL_PASS_FILE" ]] || panel_set_password

  local tmp c line=""; tmp="$(mktemp)"
  IFS=, read -ra cmds <<<"$PANEL_COMMANDS"
  for c in "${cmds[@]}"; do line+="${line:+, }/usr/local/bin/pop-in ${c# }"; done
  echo "$PANEL_USER ALL=(root) NOPASSWD: $line" > "$tmp"
  visudo -cqf "$tmp" || { rm -f "$tmp"; die "generated sudoers file is invalid"; }
  install -m 440 "$tmp" "$PANEL_SUDOERS"; rm -f "$tmp"

  local access=""
  if [[ -n "${PANEL_ACCESS_TEAM:-}${PANEL_ACCESS_AUD:-}" ]]; then
    [[ "${PANEL_ACCESS_TEAM:-}" =~ ^[a-z0-9-]{1,63}$ ]] || die "PANEL_ACCESS_TEAM: just the team name, e.g. 'yourteam'"
    [[ "${PANEL_ACCESS_AUD:-}" =~ ^[a-f0-9]{32,128}$ ]] || die "PANEL_ACCESS_AUD: the Application Audience (AUD) tag"
  fi
  [[ -n "${PANEL_ACCESS_TEAM:-}" && -n "${PANEL_ACCESS_AUD:-}" ]] \
    && access=" --access-team $PANEL_ACCESS_TEAM --access-aud $PANEL_ACCESS_AUD"
  cat > "$PANEL_UNIT" <<UNIT
[Unit]
Description=pop-in dashboard (https://$PANEL_HOST)
After=network.target docker.service
[Service]
User=$PANEL_USER
Group=$PANEL_USER
ExecStart=/usr/bin/python3 $POPIN_ROOT/ui/server.py --public $PANEL_HOST --port $PANEL_PORT --password-file $PANEL_PASS_FILE$access
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable pop-in-panel >/dev/null 2>&1
  systemctl restart pop-in-panel

  local v6=""
  ip -6 addr show dev lo 2>/dev/null | grep -q '::1' && v6="  listen [::1]:80;"
  cat > "$PANEL_NGINX" <<NGINX
# Written by \`pop-in panel on\`. Removed by \`pop-in panel off\`.
server {
  listen 127.0.0.1:80;
$v6
  server_name $PANEL_HOST;
  client_max_body_size 60m;
  location / {
    proxy_pass http://127.0.0.1:$PANEL_PORT;
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$http_cf_connecting_ip;
    proxy_read_timeout 1800s;
    proxy_send_timeout 1800s;
    proxy_buffering off;
  }
}
NGINX
  nginx -t -q || { rm -f "$PANEL_NGINX"; die "nginx rejected the dashboard config"; }
  systemctl reload nginx
  ok "dashboard on: https://$PANEL_HOST"
  [[ -n "$access" ]] && ok "Cloudflare Access checks are on" \
    || warn "only the password protects it. For a second lock, put $PANEL_HOST behind Cloudflare Access
    (docs/cloudflare.md) and set PANEL_ACCESS_TEAM and PANEL_ACCESS_AUD, then run: pop-in panel on"
}

panel_off() {
  require_root
  systemctl disable --now pop-in-panel >/dev/null 2>&1 || true
  rm -f "$PANEL_NGINX" "$PANEL_SUDOERS"
  command -v nginx &>/dev/null && nginx -t -q && systemctl reload nginx
  ok "dashboard off (the password is kept in $PANEL_PASS_FILE)"
}

cmd_panel() {
  case "${1:-}" in
    on) panel_on ;;
    off) panel_off ;;
    password)
      require_root
      id "$PANEL_USER" &>/dev/null || die "turn the dashboard on first: pop-in panel on"
      panel_set_password
      systemctl is-active --quiet pop-in-panel && systemctl restart pop-in-panel
      ok "everyone is signed out" ;;
    *) die "usage: pop-in panel on|off|password" ;;
  esac
}
