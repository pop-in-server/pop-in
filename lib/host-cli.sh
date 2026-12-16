#!/usr/bin/env bash
# pop-in commands for hosted apps: host, unhost, rollback, env, db, watch, unwatch.
# Sourced by cli/pop-in after common.sh and host.sh.
# shellcheck disable=SC2034  # HOST_BRANCH is read by host_fetch in host.sh
#
# Each hosted app keeps its state in $HOSTED_DIR/<name>/:
#   source.tar.gz meta        the version that is live (meta is written only after a good deploy)
#   prev/source.tar.gz meta   the version before it (pop-in rollback)
#   git commit failed         auto-deploy: "<url> <branch>", last deployed and last broken commit
#   status needs deploy.log   last deploy result, settings the app expects, auto-deploy output

hosted_path() {
  local d="$HOSTED_DIR/$1"
  # Early builds kept a flat <name>.tar.gz: move it into the folder layout.
  if [[ -f "$HOSTED_DIR/$1.tar.gz" && ! -d "$d" ]]; then
    mkdir -p "$d"; mv "$HOSTED_DIR/$1.tar.gz" "$d/source.tar.gz"
  fi
  echo "$d"
}
is_hosted() { [[ -f "$(hosted_path "$1")/source.tar.gz" ]]; }

# meta_get <file> <KEY>
meta_get() { [[ -f "$1" ]] && sed -n "s/^$2=//p" "$1" | head -1; return 0; }

host_status() { echo "$2 $(date +%s) ${3:-}" > "$1/status"; }

# A build failed: the old version is still running, so make it the live one again.
host_build_failed() {
  local d="$1"
  if [[ -f "$d/prev/meta" && ! -f "$d/meta" ]]; then
    mv "$d/prev/source.tar.gz" "$d/prev/meta" "$d/"; rm -rf "$d/prev"
    [[ -d "$d/prev.old" ]] && mv "$d/prev.old" "$d/prev"
  fi
  host_status "$d" failed "${HOST_GIT_COMMIT:-}"
}

# Images still needed: the live one and the one rollback would use.
host_prune_images() {
  local name="$1" d keep; d="$(hosted_path "$1")"
  keep="$(meta_get "$d/meta" IMAGE; meta_get "$d/prev/meta" IMAGE)"
  docker images "pop-in/$name" --format '{{.Repository}}:{{.Tag}}' 2>/dev/null \
    | grep -vxF -f <(echo "${keep:-none}") | xargs -r docker rmi >/dev/null 2>&1 || true
}

host_ensure_watch_timer() {
  [[ -d /run/systemd/system ]] || { warn "no systemd: run 'pop-in watch' from cron for auto-deploy"; return 0; }
  [[ -f /etc/systemd/system/pop-in-watch.timer ]] && return 0
  cat > /etc/systemd/system/pop-in-watch.service <<'UNIT'
[Unit]
Description=pop-in: deploy new commits of auto-deploy apps
After=docker.service network-online.target
[Service]
Type=oneshot
Nice=10
ExecStart=/usr/local/bin/pop-in watch
UNIT
  cat > /etc/systemd/system/pop-in-watch.timer <<'UNIT'
[Unit]
Description=pop-in: check auto-deploy repos every 2 minutes
[Timer]
OnBootSec=3min
OnUnitActiveSec=2min
[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload || true
  systemctl enable --now pop-in-watch.timer >/dev/null 2>&1 \
    && ok "auto-deploy checker on (every 2 minutes)" || warn "couldn't start pop-in-watch.timer"
}

cmd_host() {
  local name="" src="" dbs="" nodb=0 mem="" dry=0 watch=1
  HOST_BRANCH=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --db) [[ " $DB_TYPES " == *" ${2:-} "* ]] || die "--db must be one of: $DB_TYPES"
            dbs+=" $2"; shift 2 ;;
      --no-db) nodb=1; shift ;;
      --memory) [[ "${2:-}" =~ ^[0-9]+[kmg]?$ ]] || die "invalid --memory '${2:-}' (e.g. 256m)"
                mem="$2"; shift 2 ;;
      --branch) [[ "${2:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]{0,100}$ && "${2:-}" != *..* ]] \
                  || die "invalid --branch '${2:-}'"
                HOST_BRANCH="$2"; shift 2 ;;
      --no-watch) watch=0; shift ;;
      --dry-run) dry=1; shift ;;
      -*) die "unknown option '$1' (pop-in help)" ;;
      *) if [[ -z "$name" ]]; then name="$1"; elif [[ -z "$src" ]]; then src="$1"
         else die "too many arguments (pop-in help)"; fi; shift ;;
    esac
  done
  [[ -n "$name" ]] || die "usage: pop-in host <name> <folder|file.zip|file.html|https://...>"
  valid_name "$name"
  local d; d="$(hosted_path "$name")"
  if [[ $dry -eq 1 ]]; then
    ( load_config ) &>/dev/null && load_config
  else
    require_root; load_config
    # Never take over a module app or an app someone deployed another way.
    if app_exists "$name" && ! is_hosted "$name"; then
      die "'$name' already exists and wasn't made by 'pop-in host' — pick another name"
    fi
  fi

  local tmp; tmp="$(mktemp -d)"
  # shellcheck disable=SC2064  # expand now: $tmp is local
  trap "rm -rf '$tmp'" EXIT
  if [[ -z "$src" ]]; then
    is_hosted "$name" || die "nothing saved for '$name': give a folder, file or https:// link"
    log "rebuilding $name from its saved source"
    mkdir "$tmp/build"; tar -C "$tmp/build" -xzf "$d/source.tar.gz" --no-same-owner
    HOST_SRC="$tmp/build" HOST_GIT_URL="" HOST_GIT_COMMIT=""
  else
    host_fetch "$src" "$tmp"
  fi

  host_detect
  local static=0; [[ "$HOST_KIND" == static || "$HOST_KIND" == node-static ]] && static=1
  [[ $nodb -eq 0 && -z "$dbs" && $static -eq 0 ]] && dbs="$(host_detect_dbs)"
  [[ $nodb -eq 1 ]] && dbs=""
  dbs="$(tr ' ' '\n' <<<"$dbs" | awk 'NF && !seen[$0]++' | xargs)"
  [[ "$HOST_KIND" == dockerfile || "$HOST_KIND" == buildpack ]] || host_write_files
  if [[ $dry -eq 1 ]]; then host_plan "$name" "$dbs"; return 0; fi
  log "$name: $HOST_NOTE"

  # Keep the source for rebuilds, restores and rollback. The live version becomes
  # "prev" only if it deployed fine (a failed attempt never pushes a good version out).
  mkdir -p "$HOSTED_DIR" "$d"; chmod 700 "$HOSTED_DIR"
  local keepcommit=""; [[ -z "$src" ]] && keepcommit="$(meta_get "$d/meta" COMMIT)"
  rm -rf "$d/prev.old"
  if [[ -n "$src" && -f "$d/meta" ]]; then
    [[ -d "$d/prev" ]] && mv "$d/prev" "$d/prev.old"
    mkdir "$d/prev"; mv "$d/source.tar.gz" "$d/meta" "$d/prev/"
  fi
  if [[ -n "$src" ]]; then
    tar -czf "$d/source.tar.gz.tmp" -C "$HOST_SRC" \
      --exclude=./.pop-in --exclude=./.dockerignore --exclude=node_modules .
    mv "$d/source.tar.gz.tmp" "$d/source.tar.gz"
  fi

  ensure_app "$name"
  local t skip=""
  if [[ $static -eq 0 ]]; then
    dokku storage:ensure-directory "$name" >/dev/null
    grep -q ":/data" < <(dokku storage:report "$name" --storage-deploy-mounts 2>/dev/null) \
      || dokku storage:mount "$name" "$(storage_dir "$name"):/data" >/dev/null
    for t in $dbs; do host_ensure_db "$t" "$name"; skip+=" $(host_db_var "$t")"; done
    host_load_env "$name" "$skip"
  fi
  [[ -n "$mem" ]] || mem="$(meta_get "$d/meta" MEM)"
  [[ -n "$mem" ]] || { [[ $static -eq 1 ]] && mem=64m || mem="$DEFAULT_MEMORY_LIMIT"; }

  local image=""
  if [[ "$HOST_KIND" == buildpack ]]; then
    dokku resource:limit --memory "$mem" "$name" >/dev/null
    log "building $name with Dokku's buildpacks (slow the first time)"
    tar -C "$HOST_SRC" -cf - . | dokku git:from-archive --archive-type tar "$name" -- \
      || { host_build_failed "$d"; die "build failed (see the output above)"; }
  else
    local dockerfile="$HOST_SRC/.pop-in/Dockerfile"
    image="pop-in/$name:$(date +%Y%m%d%H%M%S)-$RANDOM"
    [[ "$HOST_KIND" == dockerfile ]] && dockerfile="$HOST_SRC/Dockerfile"
    [[ $static -eq 1 ]] || dokku config:set --no-restart "$name" PORT="$HOST_PORT" >/dev/null
    log "building $image (a few minutes the first time)"
    docker build -q -t "$image" -f "$dockerfile" "$HOST_SRC" >/dev/null \
      || { host_build_failed "$d"; die "build failed (see the output above)"; }
    deploy_image "$name" "$image" "$HOST_PORT" "$mem"
  fi
  {
    echo "KIND=$HOST_KIND"; echo "PORT=$HOST_PORT"; echo "MEM=$mem"; echo "IMAGE=$image"
    echo "COMMIT=${HOST_GIT_COMMIT:-$keepcommit}"; echo "DEPLOYED=$(date +%s)"
  } > "$d/meta"
  host_status "$d" ok "${HOST_GIT_COMMIT:-}"
  rm -rf "$d/prev.old"
  host_prune_images "$name"

  # Auto-deploy: a git link is watched unless --no-watch. Rebuilds keep the current setting.
  if [[ -n "$HOST_GIT_URL" && $watch -eq 1 ]]; then
    echo "$HOST_GIT_URL $HOST_GIT_BRANCH" > "$d/git"; echo "$HOST_GIT_COMMIT" > "$d/commit"
    rm -f "$d/failed"
    host_ensure_watch_timer
  elif [[ -n "$src" ]]; then
    rm -f "$d/git" "$d/commit" "$d/failed"
  fi

  cmd_sync quiet
  ok "$name is online: https://$name.$DOMAIN"
  [[ $static -eq 1 ]] || echo "    files the app writes to /data are kept across updates and backed up"
  for t in $dbs; do echo "    $t database: the app reads it from \$$(host_db_var "$t")"; done
  [[ -f "$d/git" ]] && echo "    auto-deploy: every push to '$(awk '{print $2}' "$d/git")' goes live within ~2 minutes"
  if [[ $static -eq 0 ]]; then
    host_scan_env > "$d/needs"
    local missing; missing="$(host_missing_env "$name" expects | xargs)"
    [[ -n "$missing" ]] && warn "$name expects settings that aren't set yet: $missing
    set them:  sudo pop-in env $name set ${missing%% *}=value ..."
  else
    rm -f "$d/needs"
  fi
  echo "    update it:  sudo pop-in host $name <new folder/file/link>"
}

# host_missing_env <app> <expects|maybe>: needed settings the app doesn't have.
host_missing_env() {
  local d keys; d="$(hosted_path "$1")"
  [[ -f "$d/needs" ]] || return 0
  keys=" $(dokku config:keys "$1" 2>/dev/null | xargs) "
  awk -v t="$2" '$1==t {print $2}' "$d/needs" | while read -r k; do
    [[ "$keys" == *" $k "* ]] || echo "$k"
  done
}

cmd_rollback() {
  require_root; load_config
  local name="${1:?usage: pop-in rollback <name>}" d image port mem kind
  valid_name "$name"; d="$(hosted_path "$name")"
  is_hosted "$name" || die "'$name' wasn't made by 'pop-in host'"
  [[ -f "$d/prev/meta" ]] || die "$name has no earlier version to go back to"
  image="$(meta_get "$d/prev/meta" IMAGE)"; port="$(meta_get "$d/prev/meta" PORT)"
  mem="$(meta_get "$d/prev/meta" MEM)"; kind="$(meta_get "$d/prev/meta" KIND)"
  # Swap live and previous, so a second rollback undoes the first.
  mkdir "$d/swap"
  mv "$d/source.tar.gz" "$d/swap/"; [[ -f "$d/meta" ]] && mv "$d/meta" "$d/swap/"
  mv "$d/prev/source.tar.gz" "$d/prev/meta" "$d/"
  rm -rf "$d/prev"; mv "$d/swap" "$d/prev"
  if [[ -n "$image" ]] && docker image inspect "$image" &>/dev/null; then
    log "going back to $image"
    [[ "$kind" == static || "$kind" == node-static ]] || dokku config:set --no-restart "$name" PORT="$port" >/dev/null
    deploy_image "$name" "$image" "$port" "$mem"
    sed -i "s/^DEPLOYED=.*/DEPLOYED=$(date +%s)/" "$d/meta"
    host_status "$d" ok "$(meta_get "$d/meta" COMMIT)"
  else
    log "rebuilding the earlier version of $name"
    cmd_host "$name"
  fi
  # The watcher compares against the newest commit it saw, so it waits for the next push.
  ok "$name rolled back (run 'pop-in rollback $name' again to undo)"
}

cmd_unhost() {
  require_root; load_config
  local name="${1:?usage: pop-in unhost <name>}" t svc yn d
  valid_name "$name"; d="$(hosted_path "$name")"
  is_hosted "$name" || die "'$name' wasn't made by 'pop-in host'"
  read -r -p "Take $name offline? Files in $(storage_dir "$name") are kept. [y/N] " yn
  [[ "$yn" =~ ^[Yy]$ ]] || exit 0
  for t in $DB_TYPES; do
    svc="$name-$t"
    dokku plugin:installed "$t" 2>/dev/null && dokku "$t:exists" "$svc" &>/dev/null || continue
    read -r -p "Also delete the $t database $svc? Its data is gone for good. [y/N] " yn
    if [[ "$yn" =~ ^[Yy]$ ]]; then
      dokku "$t:unlink" "$svc" "$name" >/dev/null 2>&1 || true
      dokku "$t:destroy" "$svc" --force
    fi
  done
  app_exists "$name" && dokku apps:destroy "$name" --force
  rm -rf "$d"
  docker images "pop-in/$name" -q | xargs -r docker rmi >/dev/null 2>&1 || true
  cmd_sync quiet
  ok "$name is offline"
}

cmd_db() {
  require_root; load_config
  local app="${1:?usage: pop-in db <app> <type>}" type="${2:?usage: pop-in db <app> <$DB_TYPES>}"
  valid_name "$app"
  [[ " $DB_TYPES " == *" $type "* ]] || die "type must be one of: $DB_TYPES"
  app_exists "$app" || die "no app '$app' (see: pop-in status)"
  host_ensure_db "$type" "$app"
}

# pop-in env <app> [--json] | set KEY=VALUE... | unset KEY...
cmd_env() {
  require_root; load_config
  local app="${1:?usage: pop-in env <app> [set KEY=VALUE... | unset KEY...]}" op="${2:-}" a pairs=() keys
  valid_name "$app"
  app_exists "$app" || die "no app '$app' (see: pop-in status)"
  shift 2 2>/dev/null || shift
  case "$op" in
    ""|--json)
      keys="$(dokku config:keys "$app" 2>/dev/null | grep -vE '^(DOKKU_|GIT_REV$)' | xargs || true)"
      if [[ "$op" == --json ]]; then
        printf '{"app":"%s","set":[%s],"missing":[%s],"maybe":[%s]}\n' "$app" \
          "$(json_list "$keys")" "$(json_list "$(host_missing_env "$app" expects | xargs)")" \
          "$(json_list "$(host_missing_env "$app" maybe | xargs)")"
        return 0
      fi
      echo "settings for $app (values hidden):"
      for a in $keys; do echo "  $a"; done
      [[ -n "$keys" ]] || echo "  (none)"
      a="$(host_missing_env "$app" expects | xargs)"; [[ -n "$a" ]] && warn "expected but not set: $a"
      a="$(host_missing_env "$app" maybe | xargs)"; [[ -n "$a" ]] && echo "  the code may also read: $a"
      return 0 ;;
    set)
      # Module apps with Docker options (monitor has the Docker socket) are off limits.
      [[ -z "$(dokku docker-options:report "$app" --docker-options-deploy 2>/dev/null)" ]] \
        || die "'$app' has custom docker-options — change its settings by hand"
      [[ $# -gt 0 ]] || die "usage: pop-in env $app set KEY=VALUE ..."
      for a in "$@"; do
        [[ "$a" =~ ^[A-Za-z_][A-Za-z0-9_]{0,100}=.*$ && "$a" != *$'\n'* ]] || die "use KEY=VALUE (got '${a%%=*}')"
        [[ "$a" != DOKKU_* ]] || die "DOKKU_ settings are managed by Dokku"
        pairs+=("$a")
      done
      dokku config:set "$app" "${pairs[@]}" >/dev/null
      ok "set ${#pairs[@]} setting(s) on $app; it restarted with them" ;;
    unset)
      [[ $# -gt 0 ]] || die "usage: pop-in env $app unset KEY ..."
      for a in "$@"; do
        [[ "$a" =~ ^[A-Za-z_][A-Za-z0-9_]{0,100}$ && "$a" != DOKKU_* ]] || die "invalid key '$a'"
      done
      dokku config:unset "$app" "$@" >/dev/null
      ok "removed $* from $app" ;;
    *) die "usage: pop-in env <app> [set KEY=VALUE... | unset KEY...]" ;;
  esac
}

json_list() { local x out=""; for x in $1; do out+="${out:+,}\"$x\""; done; printf '%s' "$out"; }

# Run by the pop-in-watch timer: deploy new commits of watched apps.
cmd_watch() {
  require_root; load_config
  exec 9>"${POPIN_LOCK:-/run/pop-in-watch.lock}"
  flock -n 9 || exit 0
  local d name url branch sha
  for d in "$HOSTED_DIR"/*/; do
    [[ -f "$d/git" ]] || continue
    name="$(basename "$d")"; read -r url branch < "$d/git"
    sha="$(GIT_TERMINAL_PROMPT=0 timeout 60 git ls-remote -- "$url" "refs/heads/$branch" 2>/dev/null | awk '{print $1}' || true)"
    [[ -n "$sha" ]] || { warn "$name: can't reach $(redact "$url") ($branch)"; continue; }
    [[ "$sha" == "$(cat "$d/commit" 2>/dev/null)" || "$sha" == "$(cat "$d/failed" 2>/dev/null)" ]] && continue
    log "$name: new commit ${sha:0:7} on $branch, deploying"
    if ( cmd_host "$name" "$url" --branch "$branch" ) > "$d/deploy.log" 2>&1; then
      ok "$name: ${sha:0:7} is live"
    else
      echo "$sha" > "$d/failed"; host_status "$d" failed "$sha"
      warn "$name: ${sha:0:7} failed to deploy; the previous version is still running (see: pop-in watch-log $name)"
    fi
  done
}

cmd_unwatch() {
  require_root
  local name="${1:?usage: pop-in unwatch <name>}" d
  valid_name "$name"; d="$(hosted_path "$name")"
  [[ -f "$d/git" ]] || die "$name isn't auto-deploying"
  rm -f "$d/git" "$d/commit" "$d/failed"
  ok "auto-deploy off for $name (turn it back on: pop-in host $name <git link>)"
}

cmd_watch_log() {
  require_root
  local name="${1:?usage: pop-in watch-log <name>}" d
  valid_name "$name"; d="$(hosted_path "$name")"
  [[ -f "$d/deploy.log" ]] && sed -E 's#(https://)[^/@]+@#\1***@#' "$d/deploy.log" || echo "no auto-deploy yet for $name"
}

# Extra fields for `pop-in status --json` (one JSON fragment, leading comma).
host_status_json() {
  local name="$1" d st branch="" missing=0
  is_hosted "$name" || { printf ',"hosted":false'; return 0; }
  d="$(hosted_path "$name")"; read -r st _ _ < "$d/status" 2>/dev/null || st=""
  [[ -f "$d/git" ]] && read -r _ branch < "$d/git"
  [[ -f "$d/needs" ]] && missing="$(host_missing_env "$name" expects | grep -c . || true)"
  printf ',"hosted":true,"kind":"%s","auto_deploy":"%s","last_deploy":"%s","deployed_at":"%s","can_rollback":%s,"missing_settings":%s' \
    "$(meta_get "$d/meta" KIND)" "$branch" "$st" "$(meta_get "$d/meta" DEPLOYED)" \
    "$([[ -f "$d/prev/meta" ]] && echo true || echo false)" "${missing:-0}"
}
