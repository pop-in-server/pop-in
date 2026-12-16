#!/usr/bin/env bash
# Snapshot everything needed to rebuild the box:
#   - Dokku persistent storage (/var/lib/dokku/data/storage)
#   - each app's env config, domains, ports, image
#   - pop-in state (installed modules, links) and config
# Keeps the newest $BACKUP_KEEP archives.
set -euo pipefail
source "${POPIN_ROOT:-/opt/pop-in}/lib/common.sh"
# shellcheck source=../lib/host.sh
source "${POPIN_ROOT:-/opt/pop-in}/lib/host.sh"
require_root
load_config
umask 077   # archive holds secrets; don't leave it readable before the chmod below

stamp="$(date +%Y%m%d-%H%M%S)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$BACKUP_DIR" "$work/apps" "$work/db"

for app in $(dokku apps:list 2>/dev/null | tail -n +2); do
  d="$work/apps/$app"; mkdir -p "$d"
  dokku config:export --format envfile "$app" > "$d/env" 2>/dev/null || true
  dokku domains:report "$app" --domains-app-vhosts > "$d/domains" 2>/dev/null || true
  dokku ports:report "$app" --ports-map > "$d/ports" 2>/dev/null || true
  dokku git:report "$app" --git-source-image > "$d/image" 2>/dev/null || true
  dokku storage:report "$app" --storage-deploy-mounts > "$d/mounts" 2>/dev/null || true
done
# Databases (from `pop-in host` / `pop-in db`) live outside Dokku storage: dump them.
for type in $DB_TYPES; do
  dokku plugin:installed "$type" 2>/dev/null || continue
  for p in /var/lib/dokku/services/"$type"/*/; do
    [[ -d "$p" ]] || continue
    svc="$(basename "$p")"; d="$work/db/$type/$svc"; mkdir -p "$d"
    dokku "$type:export" "$svc" > "$d/dump" 2>/dev/null || warn "couldn't export $type database $svc"
    dokku "$type:links" "$svc" > "$d/links" 2>/dev/null || true
  done
done
chmod -R go-rwx "$work"   # env files and dumps hold secrets

# A running Minecraft server keeps chunks in memory; flush them so the
# backup holds a consistent world, and pause saving while tar reads it.
if [[ -n "$(docker ps -q --filter name=^pop-in-minecraft$ 2>/dev/null)" ]]; then
  docker exec pop-in-minecraft rcon-cli save-off >/dev/null 2>&1 || true
  docker exec pop-in-minecraft rcon-cli save-all flush >/dev/null 2>&1 || true
  sleep 5
  trap 'docker exec pop-in-minecraft rcon-cli save-on >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
fi

archive="$BACKUP_DIR/pop-in-$stamp.tar.gz"
paths=()
for p in /var/lib/dokku/data/storage "$POPIN_STATE" "$POPIN_CONF"; do
  [[ -e "$p" ]] && paths+=("${p#/}")
done
tar -czf "$archive" -C "$work" apps db -C / "${paths[@]}"
chmod 600 "$archive"
ok "backup: $archive ($(du -h "$archive" | cut -f1))"

# Rotate
ls -1t "$BACKUP_DIR"/pop-in-*.tar.gz | tail -n +$((BACKUP_KEEP + 1)) | xargs -r rm -f
