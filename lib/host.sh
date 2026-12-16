#!/usr/bin/env bash
# `pop-in host`: put a folder, archive, HTML file or git repo online without
# knowing Docker, ports or buildpacks. Source, don't execute (needs common.sh).
#
#   fetch    copy the source in AS THE CALLING USER (sudo can't be used to read
#            files that user can't read), then into a root-owned build dir
#   detect   static site / Node / Python / own Dockerfile / other language
#   build    generate a Dockerfile, docker build, deploy with deploy_image
#   extras   databases the code uses, .env -> app config, /data kept across deploys
# shellcheck disable=SC2034  # HOST_* globals are read by cli/pop-in

HOSTED_DIR="$POPIN_STATE/hosted"          # saved source of every hosted app (in backups)
DB_TYPES="postgres mysql mongo redis"

# Run a command as the user who called sudo, so their file permissions apply.
as_user() {
  if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" && "$SUDO_USER" != root ]]; then
    sudo -u "$SUDO_USER" -H -- "$@"
  else
    "$@"
  fi
}

# Hide a token in https://TOKEN@github.com/... before printing a URL.
redact() { sed -E 's#(https://)[^/@]+@#\1***@#' <<<"$1"; }

# host_fetch <source> <tmp>   -> sets HOST_SRC (root-owned dir holding the project)
#   For git links also HOST_GIT_URL / HOST_GIT_BRANCH / HOST_GIT_COMMIT. Set HOST_BRANCH to pick a branch.
host_fetch() {
  HOST_GIT_URL="" HOST_GIT_BRANCH="" HOST_GIT_COMMIT=""
  local src="$1" tmp="$2" in="$2/in" out="$2/build"
  chmod 711 "$tmp"; mkdir "$in" "$out"; chmod 700 "$out"
  [[ $EUID -eq 0 && -n "${SUDO_USER:-}" ]] && chown "$SUDO_USER" "$in"
  case "$src" in
    https://*.zip|https://*.tar.gz|https://*.tgz|https://*.tar)
      log "downloading $src"
      as_user curl -fsSL --max-filesize 500000000 -o "$in/.download" -- "$src" || die "couldn't download $src"
      host_unpack "$in/.download" "$src" "$in" ;;
    https://*)
      log "cloning $(redact "$src")${HOST_BRANCH:+ ($HOST_BRANCH)}"
      GIT_TERMINAL_PROMPT=0 as_user git clone -q --depth 1 ${HOST_BRANCH:+--branch "$HOST_BRANCH"} \
        -- "$src" "$in/repo" || die "couldn't clone $(redact "$src") (is the repo public? does the branch exist?)"
      HOST_GIT_URL="$src"
      HOST_GIT_COMMIT="$(as_user git -C "$in/repo" rev-parse HEAD)"
      HOST_GIT_BRANCH="$(as_user git -C "$in/repo" rev-parse --abbrev-ref HEAD)"
      rm -rf "$in/repo/.git" 2>/dev/null || as_user rm -rf "$in/repo/.git" ;;
    -*|*://*) die "source must be a folder, a file, or an https:// link" ;;
    *)
      as_user test -r "$src" || die "can't read '$src'"
      if as_user test -d "$src"; then
        as_user tar -C "$src" --exclude=./.git --exclude=node_modules -cf - . | as_user tar -C "$in" -xf -
      else
        host_unpack "$src" "$src" "$in"
      fi ;;
  esac
  # Copy into a dir the caller can't touch, without following symlinks.
  cp -R -P --preserve=mode,timestamps "$in/." "$out/"
  rm -f "$out/.download"
  # Zips and GitHub archives usually wrap everything in one folder.
  HOST_SRC="$out"
  local entries; mapfile -t entries < <(ls -A "$out")
  if [[ ${#entries[@]} -eq 1 && -d "$out/${entries[0]}" && ! -L "$out/${entries[0]}" ]]; then
    HOST_SRC="$out/${entries[0]}"
  fi
  [[ -n "$(ls -A "$HOST_SRC")" ]] || die "nothing to host: '$src' is empty"
}

# host_unpack <file> <original-name> <dest>   (runs as the calling user)
host_unpack() {
  local f="$1" name="${2,,}" dest="$3"
  case "$name" in
    *.zip)              as_user python3 -I -m zipfile -e "$f" "$dest" || die "not a valid zip: $2" ;;
    *.tar.gz|*.tgz)     as_user tar -C "$dest" -xzf "$f" --no-same-owner || die "not a valid archive: $2" ;;
    *.tar)              as_user tar -C "$dest" -xf "$f" --no-same-owner || die "not a valid archive: $2" ;;
    *.html|*.htm)       as_user cp -- "$f" "$dest/index.html" ;;
    *) die "don't know what to do with '$2' (give a folder, .zip, .tar.gz, .html or https:// link)" ;;
  esac
}

has() { [[ -f "$HOST_SRC/$1" && ! -L "$HOST_SRC/$1" ]]; }

# Text of every dependency list, for spotting databases and frameworks.
host_deps() {
  local f
  for f in package.json requirements.txt pyproject.toml Pipfile Gemfile composer.json go.mod; do
    has "$f" && head -c 1000000 "$HOST_SRC/$f"
  done
  has prisma/schema.prisma && grep -h 'provider' "$HOST_SRC/prisma/schema.prisma"
  return 0
}

# host_detect -> HOST_KIND, HOST_ROOT (static), HOST_PORT, HOST_CMD, HOST_NOTE
#   kinds: dockerfile node node-static python static buildpack
host_detect() {
  HOST_KIND="" HOST_ROOT="." HOST_PORT=5000 HOST_CMD="" HOST_NOTE="" HOST_EXTRA_PIP=""
  local procfile=""
  has Procfile && procfile="$(sed -n 's/^web:[[:space:]]*//p' "$HOST_SRC/Procfile" | head -1)"

  if has Dockerfile; then
    HOST_KIND=dockerfile
    HOST_PORT="$(grep -oiE '^[[:space:]]*EXPOSE[[:space:]]+[0-9]+' "$HOST_SRC/Dockerfile" | grep -oE '[0-9]+$' | head -1 || true)"
    HOST_PORT="${HOST_PORT:-5000}"
    HOST_NOTE="your Dockerfile, port $HOST_PORT"
  elif has package.json; then
    local scripts
    scripts="$(python3 -I -c 'import json,sys
s=(json.load(open(sys.argv[1])).get("scripts") or {})
print(" ".join(k for k in ("start","build") if k in s))' "$HOST_SRC/package.json" 2>/dev/null)" \
      || die "package.json isn't valid JSON"
    if [[ -n "$procfile" || " $scripts " == *" start "* ]]; then
      HOST_KIND=node; HOST_CMD="${procfile:-PM start}"
      HOST_NOTE="Node.js app"
      host_guess_port 'process\.env\.PORT' 'listen\([[:space:]]*[0-9]{2,5}' js,mjs,cjs,ts
    elif [[ " $scripts " == *" build "* ]]; then
      HOST_KIND=node-static; HOST_PORT=80
      HOST_NOTE="JavaScript site (built with 'build', then served as static files)"
    else
      local main
      main="$(python3 -I -c 'import json,sys
print(json.load(open(sys.argv[1])).get("main") or "index.js")' "$HOST_SRC/package.json")"
      if has "$main" || has server.js || has app.js; then
        has "$main" || { has server.js && main=server.js; } || main=app.js
        HOST_KIND=node; HOST_CMD="node $main"; HOST_NOTE="Node.js app"
        host_guess_port 'process\.env\.PORT' 'listen\([[:space:]]*[0-9]{2,5}' js,mjs,cjs,ts
      else
        host_detect_static   # package.json only for tooling: treat as a plain site
      fi
    fi
  elif has requirements.txt || has pyproject.toml || has Pipfile; then
    HOST_KIND=python; HOST_NOTE="Python app"
    host_python_cmd "$procfile"
  elif [[ -n "$procfile" ]] || has go.mod || has Gemfile || has composer.json || has Cargo.toml \
       || has pom.xml || has build.gradle || compgen -G "$HOST_SRC/*.php" >/dev/null; then
    HOST_KIND=buildpack; HOST_NOTE="app built by Dokku's buildpacks (first build downloads ~1.5 GB)"
  else
    host_detect_static
  fi
  return 0
}

host_detect_static() {
  local d
  for d in . public site docs dist build _site www html; do
    if [[ -f "$HOST_SRC/$d/index.html" && ! -L "$HOST_SRC/$d" ]]; then HOST_ROOT="$d"; break; fi
  done
  if [[ "$HOST_ROOT" == . && ! -f "$HOST_SRC/index.html" ]] \
     && ! compgen -G "$HOST_SRC/*.htm*" >/dev/null; then
    die "couldn't tell what this is: no index.html, package.json, requirements.txt, Dockerfile or Procfile"
  fi
  HOST_KIND=static; HOST_PORT=80; HOST_NOTE="static site"
  if [[ "$HOST_ROOT" != . ]]; then HOST_NOTE="static site (from $HOST_ROOT/)"; fi
}

# host_guess_port <env-regex> <literal-regex> <exts>
# Apps that read $PORT get 5000. Apps with a hard-coded port keep theirs.
host_guess_port() {
  local inc=() e lit
  IFS=, read -ra exts <<<"$3"
  for e in "${exts[@]}"; do inc+=(--include="*.$e"); done
  grep -rqsE "${inc[@]}" --exclude-dir=node_modules --exclude-dir=.venv "$1" "$HOST_SRC" && return 0
  lit="$(grep -rhosE "${inc[@]}" --exclude-dir=node_modules --exclude-dir=.venv "$2" "$HOST_SRC" \
    | grep -oE '[0-9]{2,5}' | head -1 || true)"
  [[ -n "$lit" ]] && HOST_PORT="$lit"
  return 0
}

host_python_cmd() {
  local procfile="$1" deps f mod var
  deps="$(host_deps | tr 'A-Z' 'a-z')"
  if [[ -n "$procfile" ]]; then HOST_CMD="$procfile"; return; fi
  if has manage.py; then
    f="$(cd "$HOST_SRC" && ls -d ./*/wsgi.py 2>/dev/null | head -1 || true)"
    [[ -n "$f" ]] || die "Django project without a wsgi.py"
    mod="$(basename "$(dirname "$f")")"
    HOST_CMD="gunicorn -b 0.0.0.0:\$PORT $mod.wsgi"; HOST_EXTRA_PIP=gunicorn
    HOST_NOTE="Django app"; return
  fi
  for f in app.py main.py server.py run.py wsgi.py application.py streamlit_app.py; do
    has "$f" && break; f=""
  done
  [[ -n "$f" ]] || die "Python project, but no app.py/main.py/server.py and no Procfile 'web:' line"
  mod="${f%.py}"
  if [[ "$deps" == *streamlit* ]]; then
    HOST_CMD="streamlit run $f --server.port \$PORT --server.address 0.0.0.0 --server.headless true"
    HOST_NOTE="Streamlit app"
  elif [[ "$deps" == *fastapi* ]]; then
    var="$(grep -oE '^[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=[[:space:]]*FastAPI\(' "$HOST_SRC/$f" | head -1 | grep -oE '^[A-Za-z_][A-Za-z0-9_]*' || true)"
    HOST_CMD="uvicorn $mod:${var:-app} --host 0.0.0.0 --port \$PORT"; HOST_EXTRA_PIP=uvicorn
    HOST_NOTE="FastAPI app"
  elif [[ "$deps" == *flask* ]]; then
    var="$(grep -oE '^[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=[[:space:]]*Flask\(' "$HOST_SRC/$f" | head -1 | grep -oE '^[A-Za-z_][A-Za-z0-9_]*' || true)"
    HOST_CMD="gunicorn -b 0.0.0.0:\$PORT $mod:${var:-app}"; HOST_EXTRA_PIP=gunicorn
    HOST_NOTE="Flask app"
  else
    HOST_CMD="python3 $f"
    host_guess_port "environ.*PORT|getenv\\(['\"]PORT" 'port[[:space:]]*=[[:space:]]*[0-9]{2,5}' py
  fi
}

# Databases the code talks to, from its dependency lists.
host_detect_dbs() {
  local deps; deps="$(host_deps | tr 'A-Z' 'a-z')"
  local out=()
  grep -qE '"pg"|"postgres"|psycopg|asyncpg|pg-promise|postgresql|jackc/pgx|lib/pq' <<<"$deps" && out+=(postgres)
  grep -qE 'mysql|mariadb' <<<"$deps" && out+=(mysql)
  grep -qE 'mongoose|mongodb|pymongo|motor|mongoengine' <<<"$deps" && out+=(mongo)
  grep -qE '"redis"|ioredis|bullmq|^redis|[^a-z-]redis[^a-z-]' <<<"$deps" && out+=(redis)
  echo "${out[*]}"
}

# Package manager for a Node project.
host_pm() {
  if has pnpm-lock.yaml; then echo "pnpm"; elif has yarn.lock; then echo "yarn"; else echo "npm"; fi
}
host_pm_install() {
  case "$(host_pm)" in
    pnpm) echo "corepack enable && pnpm install --frozen-lockfile=false" ;;
    yarn) echo "corepack enable && yarn install" ;;
    *)    if has package-lock.json; then echo "npm ci --include=dev"; else echo "npm install --include=dev"; fi ;;
  esac
}

# host_write_files: Dockerfile (+ nginx.conf) under $HOST_SRC/.pop-in, .dockerignore at the root.
host_write_files() {
  local d="$HOST_SRC/.pop-in" pm; mkdir -p "$d"; pm="$(host_pm)"
  case "$HOST_KIND" in
    static|node-static)
      local fallback='=404'
      [[ "$HOST_KIND" == node-static ]] && fallback='/index.html'   # single-page apps route in JS
      cat > "$d/nginx.conf" <<EOF
server {
  listen 80;
  root /usr/share/nginx/html;
  index index.html index.htm;
  disable_symlinks on;
  gzip on;
  gzip_types text/css application/javascript application/json image/svg+xml;
  location ~ /\.(?!well-known) { return 404; }
  location / { try_files \$uri \$uri/ \$uri.html $fallback; }
  error_page 404 /404.html;
}
EOF
      # A folder of files with no index.html: list them.
      if [[ "$HOST_KIND" == static && ! -f "$HOST_SRC/$HOST_ROOT/index.html" ]]; then
        sed -i 's/^  index index.html index.htm;/  index index.html index.htm;\n  autoindex on;/' "$d/nginx.conf"
      fi
      printf '**/.*\n!.pop-in\n!**/.well-known\nnode_modules\n' > "$HOST_SRC/.dockerignore"
      ;;
    *) printf '.git\nnode_modules\n__pycache__\n.venv\nvenv\n.env\n.env.*\n' > "$HOST_SRC/.dockerignore" ;;
  esac

  case "$HOST_KIND" in
    static)
      cat > "$d/Dockerfile" <<EOF
FROM nginx:1-alpine
COPY .pop-in/nginx.conf /etc/nginx/conf.d/default.conf
COPY $HOST_ROOT/ /usr/share/nginx/html/
RUN rm -rf /usr/share/nginx/html/.pop-in
EOF
      ;;
    node-static)
      cat > "$d/Dockerfile" <<EOF
FROM node:22-slim AS build
WORKDIR /app
COPY . .
RUN $(host_pm_install) && $pm run build
RUN mkdir /out && for d in dist build out public _site; do \\
      if [ -f "\$d/index.html" ]; then cp -r "\$d"/. /out/; break; fi; done && \\
    test -f /out/index.html || (echo "build finished but no index.html in dist/, build/ or out/" && false)
FROM nginx:1-alpine
COPY .pop-in/nginx.conf /etc/nginx/conf.d/default.conf
COPY --from=build /out/ /usr/share/nginx/html/
EOF
      ;;
    node)
      local build=""
      python3 -I -c 'import json,sys; sys.exit(0 if "build" in (json.load(open(sys.argv[1])).get("scripts") or {}) else 1)' \
        "$HOST_SRC/package.json" && build="RUN $pm run build"
      cat > "$d/Dockerfile" <<EOF
FROM node:22-slim
WORKDIR /app
COPY package*.json yarn.lock* pnpm-lock.yaml* ./
RUN $(host_pm_install)
COPY . .${build:+
$build}
ENV NODE_ENV=production PORT=$HOST_PORT DATA_DIR=/data
EXPOSE $HOST_PORT
CMD exec ${HOST_CMD//PM/$pm}
EOF
      ;;
    python)
      local install
      if has requirements.txt; then install="pip install --no-cache-dir -r requirements.txt"
      elif has Pipfile; then install="pip install --no-cache-dir pipenv && pipenv install --system --skip-lock"
      else install="pip install --no-cache-dir ."; fi
      [[ -n "${HOST_EXTRA_PIP:-}" ]] && install+=" && pip install --no-cache-dir $HOST_EXTRA_PIP"
      cat > "$d/Dockerfile" <<EOF
FROM python:3.12-slim
WORKDIR /app
ENV PYTHONUNBUFFERED=1 PORT=$HOST_PORT DATA_DIR=/data
COPY . .
RUN $install
EXPOSE $HOST_PORT
CMD exec $HOST_CMD
EOF
      ;;
  esac
}

# Print what would happen (for --dry-run, the web UI and the MCP server).
host_plan() {
  echo "what:     $HOST_NOTE"
  echo "url:      https://$1.${DOMAIN:-your-domain}"
  [[ -n "$HOST_CMD" ]] && echo "starts:   ${HOST_CMD//PM/$(host_pm)}"
  [[ " static node-static buildpack " == *" $HOST_KIND "* ]] || echo "port:     $HOST_PORT"
  echo "database: ${2:-none}"
  if [[ -f "$HOST_SRC/.pop-in/Dockerfile" ]]; then
    echo "--- generated Dockerfile ---"; cat "$HOST_SRC/.pop-in/Dockerfile"
  fi
}

host_ensure_plugin() {
  local type="$1"
  dokku plugin:installed "$type" 2>/dev/null && return 0
  log "installing the Dokku $type plugin (one time)"
  dokku plugin:install "https://github.com/dokku/dokku-$type.git" --name "$type" >/dev/null
}

# host_ensure_db <type> <app>: create <app>-<type> and link it (sets DATABASE_URL etc.)
host_ensure_db() {
  local type="$1" app="$2" svc="$2-$1"
  host_ensure_plugin "$type"
  if ! dokku "$type:exists" "$svc" &>/dev/null; then
    log "creating $type database $svc"
    dokku "$type:create" "$svc" >/dev/null
  fi
  dokku "$type:linked" "$svc" "$app" &>/dev/null || dokku "$type:link" "$svc" "$app" >/dev/null
  ok "$type ready ($(host_db_var "$type") is set for $app)"
}

host_db_var() {
  case "$1" in redis) echo REDIS_URL;; mongo) echo MONGO_URL;; *) echo DATABASE_URL;; esac
}

# Copy KEY=VALUE lines from the project's .env into the app config.
host_load_env() {
  local app="$1" skip="$2" line key val envs=()
  has .env || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line#export }"
    [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    key="${BASH_REMATCH[1]}" val="${BASH_REMATCH[2]}"
    [[ " PORT DATA_DIR $skip " == *" $key "* ]] && continue
    [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]] && val="${BASH_REMATCH[1]}"
    envs+=("$key=$val")
  done < "$HOST_SRC/.env"
  [[ ${#envs[@]} -gt 0 ]] || return 0
  dokku config:set --no-restart "$app" "${envs[@]}" >/dev/null
  ok "copied ${#envs[@]} setting(s) from .env"
}

# Settings the app needs. Writes "expects KEY" (from .env.example and similar files)
# and "maybe KEY" (names the code reads) to stdout.
ENV_IGNORE=" PORT NODE_ENV DATA_DIR DATABASE_URL REDIS_URL MONGO_URL HOST HOSTNAME HOME PATH PWD
  DEBUG CI TZ LANG USER SHELL TERM PYTHONPATH PYTHONUNBUFFERED VERCEL NETLIFY "
host_scan_env() {
  local f seen=" " k
  for f in .env.example .env.sample .env.template .env.dist example.env; do
    has "$f" || continue
    while read -r k; do
      [[ "$ENV_IGNORE$seen" == *" $k "* ]] && continue
      seen+="$k "; echo "expects $k"
    done < <(sed -nE 's/^(export )?([A-Za-z_][A-Za-z0-9_]*)=.*/\2/p' "$HOST_SRC/$f")
  done
  while read -r k; do
    [[ "$ENV_IGNORE$seen" == *" $k "* ]] && continue
    seen+="$k "; echo "maybe $k"
  done < <(grep -rhoE --include='*.js' --include='*.mjs' --include='*.cjs' --include='*.ts' --include='*.py' \
             --exclude-dir=node_modules --exclude-dir=.venv --exclude-dir=venv --exclude-dir=dist \
             --exclude-dir=build --exclude-dir=.next \
             "process\.env\.[A-Z][A-Z0-9_]+|process\.env\[['\"][A-Z][A-Z0-9_]+|environ\.get\(['\"][A-Z][A-Z0-9_]+|environ\[['\"][A-Z][A-Z0-9_]+|getenv\(['\"][A-Z][A-Z0-9_]+" \
             "$HOST_SRC" 2>/dev/null | grep -oE '[A-Z][A-Z0-9_]+$' | sort -u | head -40 || true)
  return 0
}
