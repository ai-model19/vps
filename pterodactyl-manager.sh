#!/bin/bash
# ============================================================
#   Pterodactyl Panel + Wings Manager  (v2 — full automation)
# ============================================================
#   What this script automates end-to-end:
#     - Panel install (PHP, MariaDB, Nginx, Redis, Composer, Panel, admin user)
#     - Wings install + Node + Location + Allocation, created AUTOMATICALLY
#       via the Panel's Application API (no manual "Create Node" form!)
#     - Auto-fixes the issues that cause a node to stay offline ("red heart"):
#         * Wings SSL enabled without a real cert -> crash loop
#         * Mixed Content (Panel on https, Wings reachable only over http)
#         * WebSocket 403 (allowed_origins empty)
#         * Wrong daemon port vs the port actually reachable from outside
#     - Restart everything
#     - Install requirements only
#
#   The ONLY manual step left: generate an Application API key in
#   Admin -> Application API -> Create New (can't be done headless/safely).
# ============================================================

# NOTE: deliberately not using 'set -e' here — API calls that return an error
# page (HTML/JSON error) must be inspected and reported, not silently kill the
# whole script. Each step below checks its own result explicitly.

# ---------- colors ----------
R='\033[0m'; B='\033[1m'
GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'

info()  { echo -e " \033[1;36m➜\033[0m $1"; }
ok()    { echo -e " \033[1;32m✔\033[0m $1"; }
warn()  { echo -e " \033[1;33m⚠\033[0m $1"; }
fail()  { echo -e " \033[1;31m✖ $1${R}"; exit 1; }

# ---------- rainbow text ----------
rainbow() {
  local text="$1" i=0 ch
  local colors=(196 202 208 214 220 226 190 154 118 82 46 47 48 49 50 51 45 39 33 27 21 57 93 129 165 201)
  while IFS= read -r -n1 ch; do
    [ -z "$ch" ] && ch=" "
    printf '\033[38;5;%sm%s' "${colors[$((i % ${#colors[@]}))]}" "$ch"
    i=$((i+1))
  done <<< "$text"
  printf '%b' "$R"
}

# ---------- animated banner ----------
banner() {
  clear
  local W=60
  local border; border=$(printf '═%.0s' $(seq 1 $W))
  echo
  echo -e "\033[1;38;5;93m  ╔${border}╗${R}"
  echo -e "\033[1;38;5;93m  ║${R}$(printf '%*s' $(( (W-19)/2 )) '')$(rainbow "PTERODACTYL MANAGER")$(printf '%*s' $(( W-19-(W-19)/2 )) '')\033[1;38;5;93m║${R}"
  echo -e "\033[1;38;5;93m  ║${R}\033[38;5;245m$(printf '%*s' $(( (W-30)/2 )) '')Panel + Wings, fully automated$(printf '%*s' $(( W-30-(W-30)/2 )) '')${R}\033[1;38;5;93m║${R}"
  echo -e "\033[1;38;5;93m  ╚${border}╝${R}"
  echo -e "          \033[38;5;240mcrafted with care by \033[1;38;5;201m✦ rafi.cs ✦\033[0m"
  echo
}

# ---------- spinner ----------
run_task() {
  local msg="$1"; shift
  local frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
  local colors=(196 202 208 214 220 226 118 46 51 39 33 129 201 199)
  local i=0
  ( "$@" ) >/tmp/run_task.log 2>&1 &
  local pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    local col=${colors[$((i % ${#colors[@]}))]}
    local col2=${colors[$(((i+5) % ${#colors[@]}))]}
    printf '\r \033[38;5;%sm%s\033[0m \033[38;5;%sm%s\033[0m\033[K' "$col" "${frames[$((i % 10))]}" "$col2" "$msg"
    i=$((i+1)); sleep 0.08
  done
  wait "$pid"; local rc=$?
  if [ $rc -eq 0 ]; then
    printf '\r \033[1;32m✔\033[0m %s\033[K\n' "$msg"
  else
    printf '\r \033[1;31m✖\033[0m %s \033[38;5;240m(failed, see /tmp/run_task.log)\033[0m\033[K\n' "$msg"
  fi
  return $rc
}

press_enter() { read -rp "Press Enter to continue..." _; }

# ------------------------------------------------------------
# Detect system specs and recommend safe allocation values
# ------------------------------------------------------------
detect_specs() {
  CPU_CORES=$(nproc)
  RAM_TOTAL_MB=$(free -m | awk '/^Mem:/{print $2}')
  DISK_AVAIL_MB=$(df -m / | awk 'NR==2{print $4}')

  # Leave headroom for the OS: ~1GB RAM, ~5GB disk
  REC_MEMORY_MB=$(( RAM_TOTAL_MB > 2048 ? RAM_TOTAL_MB - 1024 : RAM_TOTAL_MB / 2 ))
  REC_DISK_MB=$(( DISK_AVAIL_MB > 10000 ? DISK_AVAIL_MB - 5000 : DISK_AVAIL_MB / 2 ))

  echo -e "${B}--- Detected system specs ---${R}"
  echo -e "  CPU cores:      ${CYAN}${CPU_CORES}${R}"
  echo -e "  Total RAM:      ${CYAN}${RAM_TOTAL_MB} MiB${R}"
  echo -e "  Disk available: ${CYAN}${DISK_AVAIL_MB} MiB${R}"
  echo -e "${B}--- Recommended allocation (leaves headroom for the OS) ---${R}"
  echo -e "  Memory for servers: ${GREEN}${REC_MEMORY_MB} MiB${R}"
  echo -e "  Disk for servers:   ${GREEN}${REC_DISK_MB} MiB${R}"
  echo
}

require_root() {
  if [ "$EUID" -ne 0 ] && ! sudo -n true 2>/dev/null; then
    warn "This script needs sudo. You may be prompted for your password."
  fi
}

# ------------------------------------------------------------
# Shared: base package installation
# ------------------------------------------------------------
install_requirements() {
  run_task "Updating system packages"      bash -c "sudo apt update -y && sudo apt upgrade -y"
  run_task "Installing base tools"         sudo apt install -y software-properties-common curl apt-transport-https ca-certificates gnupg lsb-release jq

  if ! command -v php8.3 >/dev/null 2>&1; then
    run_task "Adding PHP repository"       bash -c "sudo apt install -y debsuryorg-repository-php 2>/dev/null || sudo add-apt-repository -y ppa:ondrej/php"
    run_task "Refreshing package list"     sudo apt update -y
    run_task "Installing PHP 8.3"          sudo apt install -y php8.3 php8.3-common php8.3-cli php8.3-gd php8.3-mysql php8.3-mbstring php8.3-bcmath php8.3-xml php8.3-fpm php8.3-curl php8.3-zip php8.3-intl php8.3-sqlite3
  else
    ok "PHP 8.3 already installed"
  fi

  if ! command -v composer >/dev/null 2>&1; then
    run_task "Installing Composer" bash -c "curl -sS https://getcomposer.org/installer | php && sudo mv composer.phar /usr/local/bin/composer"
  else
    ok "Composer already installed"
  fi

  if ! command -v mariadb >/dev/null 2>&1 && ! command -v mysql >/dev/null 2>&1; then
    run_task "Installing MariaDB" sudo apt install -y mariadb-server
    run_task "Enabling MariaDB"   sudo systemctl enable --now mariadb
  else
    ok "MariaDB already installed"
  fi

  run_task "Installing Nginx"  sudo apt install -y nginx
  run_task "Enabling Nginx"    sudo systemctl enable --now nginx
  run_task "Installing Redis"  sudo apt install -y redis-server
  run_task "Enabling Redis"    sudo systemctl enable --now redis-server

  if ! command -v docker >/dev/null 2>&1; then
    run_task "Installing Docker" bash -c "curl -sSL https://get.docker.com/ | sudo bash"
  fi
  run_task "Enabling Docker" sudo systemctl enable --now docker

  ok "All base requirements installed."
}

# ------------------------------------------------------------
# Option 1: Install Panel
# ------------------------------------------------------------
install_panel() {
  echo -e "${B}=== Panel Installation ===${R}"
  detect_specs
  read -rp "Panel domain (e.g. panel.example.com or your-vm.boxd.sh): " APP_URL
  read -rp "Admin email address: " ADMIN_EMAIL
  read -rp "Admin username [admin]: " ADMIN_USER
  ADMIN_USER=${ADMIN_USER:-admin}
  read -rp "Admin first name [Admin]: " ADMIN_FIRST
  ADMIN_FIRST=${ADMIN_FIRST:-Admin}
  read -rp "Admin last name [User]: " ADMIN_LAST
  ADMIN_LAST=${ADMIN_LAST:-User}
  read -rsp "Admin password (hidden): " ADMIN_PASS; echo
  read -rp "Timezone [UTC]: " TZ_INPUT
  TZ_INPUT=${TZ_INPUT:-UTC}

  DB_PASS=$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 24)

  install_requirements

  run_task "Creating database" bash -c "sudo mysql -e \"CREATE DATABASE IF NOT EXISTS panel;\""
  run_task "Creating database user" bash -c "sudo mysql -e \"CREATE USER IF NOT EXISTS 'pterodactyl'@'127.0.0.1' IDENTIFIED BY '${DB_PASS}'; GRANT ALL PRIVILEGES ON panel.* TO 'pterodactyl'@'127.0.0.1' WITH GRANT OPTION; FLUSH PRIVILEGES;\""

  sudo mkdir -p /var/www/pterodactyl
  sudo chown -R "$USER":"$USER" /var/www/pterodactyl
  cd /var/www/pterodactyl

  run_task "Downloading Panel" bash -c "curl -sL -o panel.tar.gz https://github.com/pterodactyl/panel/releases/latest/download/panel.tar.gz && tar -xzf panel.tar.gz"
  chmod -R 755 storage/* bootstrap/cache/
  cp .env.example .env

  run_task "Installing Composer dependencies (this takes a while)" composer install --no-dev --optimize-autoloader --no-interaction

  php artisan key:generate --force >/dev/null

  run_task "Configuring environment" php artisan p:environment:setup \
    --author="${ADMIN_EMAIL}" --url="https://${APP_URL}" --timezone="${TZ_INPUT}" \
    --cache=redis --session=redis --queue=redis \
    --redis-host=127.0.0.1 --redis-pass= --redis-port=6379 \
    --settings-ui=true --telemetry=false --no-interaction

  run_task "Configuring database connection" php artisan p:environment:database \
    --host=127.0.0.1 --port=3306 --database=panel --username=pterodactyl \
    --password="${DB_PASS}" --no-interaction

  run_task "Running migrations + seeders" php artisan migrate --seed --force

  run_task "Creating admin user" php artisan p:user:make \
    --email="${ADMIN_EMAIL}" --username="${ADMIN_USER}" \
    --name-first="${ADMIN_FIRST}" --name-last="${ADMIN_LAST}" \
    --password="${ADMIN_PASS}" --admin=1 --no-interaction

  sudo chown -R www-data:www-data /var/www/pterodactyl/*

  ( sudo crontab -l 2>/dev/null | grep -v 'pterodactyl/artisan schedule:run' ; \
    echo "* * * * * php /var/www/pterodactyl/artisan schedule:run >> /dev/null 2>&1" ) | sudo crontab -
  ok "Cron job installed"

  sudo rm -f /etc/nginx/sites-enabled/default
  sudo tee /etc/nginx/sites-available/pterodactyl.conf > /dev/null <<NGINXEOF
server {
    listen 80;
    server_name ${APP_URL};
    root /var/www/pterodactyl/public;
    index index.php;
    access_log /var/log/nginx/pterodactyl.app-access.log;
    error_log  /var/log/nginx/pterodactyl.app-error.log error;
    client_max_body_size 100m;
    client_body_timeout 120s;
    sendfile off;
    location / { try_files \$uri \$uri/ /index.php?\$query_string; }
    location ~ \.php\$ {
        fastcgi_split_path_info ^(.+\.php)(/.+)\$;
        fastcgi_pass unix:/run/php/php8.3-fpm.sock;
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_param PHP_VALUE "upload_max_filesize = 100M \n post_max_size=100M";
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param HTTP_AUTHORIZATION \$http_authorization;
    }
    location ~ /\.ht { deny all; }
}
NGINXEOF
  sudo ln -sf /etc/nginx/sites-available/pterodactyl.conf /etc/nginx/sites-enabled/pterodactyl.conf
  run_task "Restarting Nginx" bash -c "sudo nginx -t && sudo systemctl restart nginx"

  echo
  ok "Panel installation complete!"
  echo -e "${B}======================================================${R}"
  echo -e "  URL:       ${CYAN}http://${APP_URL}${R}  (add TLS/reverse-proxy for https)"
  echo -e "  Admin:     ${CYAN}${ADMIN_USER}${R} / (the password you typed)"
  echo -e "  DB user:   pterodactyl"
  echo -e "  DB pass:   ${YELLOW}${DB_PASS}${R}   ${RED}(save this now, shown only once)${R}"
  echo -e "${B}======================================================${R}"
  echo
  echo -e "${B}Next step to fully automate Wings/Node creation:${R}"
  echo "  1. Log into the Panel as admin"
  echo "  2. Go to: Admin Settings -> Application API -> Create New"
  echo "  3. Give it 'Read & Write' on everything, copy the generated key"
  echo "  4. Run this script again and choose option 2 (Install Wings), it will"
  echo "     ask for that key and build the Location + Node + Allocation itself."
  press_enter
}

# ------------------------------------------------------------
# Helper: call the Panel Application API
# ------------------------------------------------------------
# Some hosting providers (e.g. boxd.sh) put a bot-detection/challenge proxy in
# front of the public domain, which serves an HTML "please wait" page to
# non-browser clients like curl instead of reaching the actual app. If that
# happens, and this script is running on the SAME machine as the Panel, we
# transparently retry against 127.0.0.1 with a Host header, which goes
# straight to Nginx/Laravel and skips that outer proxy entirely.
_api_raw() {
  local base="$1" method="$2" path="$3" body="$4" hostheader="$5"
  local hostarg=()
  [ -n "$hostheader" ] && hostarg=(-H "Host: ${hostheader}")
  if [ -n "$body" ]; then
    curl -sS -k -X "$method" "${base}${path}" "${hostarg[@]}" \
      -H "Authorization: Bearer ${API_KEY}" \
      -H "Accept: application/json" \
      -H "Content-Type: application/json" \
      -d "$body"
  else
    curl -sS -k -X "$method" "${base}${path}" "${hostarg[@]}" \
      -H "Authorization: Bearer ${API_KEY}" \
      -H "Accept: application/json"
  fi
}

API_USED_FALLBACK=0
api_call() {
  local method="$1" path="$2" body="$3"
  local resp
  resp=$(_api_raw "$PANEL_URL" "$method" "$path" "$body")
  if ! echo "$resp" | jq empty >/dev/null 2>&1; then
    local host_only
    host_only=$(echo "$PANEL_URL" | sed -E 's#^https?://##' | sed 's#/$##')
    local local_resp
    local_resp=$(_api_raw "http://127.0.0.1" "$method" "$path" "$body" "$host_only")
    if echo "$local_resp" | jq empty >/dev/null 2>&1; then
      resp="$local_resp"
      API_USED_FALLBACK=1
    fi
  fi
  echo "$resp"
}

# ------------------------------------------------------------
# Robust, idempotent config.yml fixer (Python + PyYAML instead of
# fragile sed/grep text matching, which broke in practice because:
#   - The Panel's API can return the config as JSON, not YAML, and
#     JSON's "\/" escapes are invalid YAML escapes -> Wings crash loop
#   - "allowed_origins" can come back as an empty array OR as JSON
#     null depending on the Panel version/DB state, and a sed pattern
#     written for one case silently does nothing for the other
#   - Re-running this across restarts needs to be safe to repeat
# This single function normalizes ssl/ports/allowed_origins/remote
# correctly no matter what shape the input config is in (JSON or YAML).
# ------------------------------------------------------------
ensure_python_yaml() {
  if ! python3 -c "import yaml" >/dev/null 2>&1; then
    run_task "Installing python3-yaml (needed to safely edit Wings config)" sudo apt install -y python3-yaml
  fi
}

apply_wings_config_fix() {
  # $1 = panel origin to allow (for allowed_origins / WebSocket CORS)
  # $2 = optional remote override (e.g. http://127.0.0.1 to bypass a
  #      bot-challenge proxy that blocks Wings' own outbound requests)
  #
  # IMPORTANT: this reads and writes /etc/pterodactyl/config.yml directly
  # inside the Python process (not via a shell pipe into stdin) -- piping
  # data into `python3 -` while ALSO using a heredoc for the script itself
  # is a trap: the heredoc wins control of stdin, the piped config data is
  # silently discarded, and the "fix" would overwrite the whole file with
  # only the handful of keys this script sets (token/uuid/remote/etc. all
  # gone). Reading/writing the file by path from inside Python avoids that
  # entirely.
  local panel_origin="$1" remote_override="$2"
  ensure_python_yaml

  if [ ! -f /etc/pterodactyl/config.yml ]; then
    fail "No /etc/pterodactyl/config.yml found to fix."
  fi

  if ! sudo python3 - "$panel_origin" "$remote_override" <<'PYEOF'
import sys, os, yaml

panel_origin = sys.argv[1] if len(sys.argv) > 1 else ""
remote_override = sys.argv[2] if len(sys.argv) > 2 else ""
path = "/etc/pterodactyl/config.yml"

with open(path) as f:
    data = yaml.safe_load(f) or {}

if not isinstance(data, dict):
    print("config root is not a mapping -- refusing to touch it", file=sys.stderr)
    sys.exit(1)

# -- Force Wings to always bind its REAL internal ports --
api = data.setdefault("api", {})
api["port"] = 8080

ssl = api.setdefault("ssl", {})
cert = ssl.get("cert")
key = ssl.get("key")
has_real_cert = bool(cert) and bool(key) and os.path.isfile(cert) and os.path.isfile(key)
if not has_real_cert:
    ssl["enabled"] = False

system = data.setdefault("system", {})
sftp = system.setdefault("sftp", {})
sftp["bind_port"] = 2022

# -- allowed_origins: handle null, missing, or already-populated list --
origins = data.get("allowed_origins")
if not isinstance(origins, list):
    origins = []
if panel_origin and panel_origin not in origins:
    origins.append(panel_origin)
data["allowed_origins"] = origins

# -- remote override (bypass a bot-challenge proxy if needed) --
if remote_override:
    data["remote"] = remote_override

with open(path, "w") as f:
    yaml.dump(data, f, default_flow_style=False, sort_keys=False)
PYEOF
  then
    echo -e "${RED}Could not safely fix config.yml -- see the Python error above.${R}"
    fail "Aborting rather than risk a broken config."
  fi

  ok "Config normalized (internal ports, SSL, allowed_origins$( [ -n "$remote_override" ] && echo ", remote" ))"
}

# ------------------------------------------------------------
# Option 2: Install Wings + auto-create Location/Node/Allocation via API
# ------------------------------------------------------------
install_wings() {
  echo -e "${B}=== Wings Installation (fully automated) ===${R}"
  detect_specs

  read -rp "Panel URL (e.g. https://panel.example.com, no trailing slash): " PANEL_URL
  PANEL_URL="${PANEL_URL%/}"   # strip a trailing slash if the user included one

  read -rsp "Application API key (from Admin -> Application API, input is hidden): " API_KEY; echo
  if [ -z "$API_KEY" ]; then
    fail "No key was entered (empty input). Paste it and press Enter."
  fi
  if [ "${#API_KEY}" -lt 10 ]; then
    echo -e "${RED}That key looks too short (${#API_KEY} characters) to be a real API key.${R}"
    fail "Check your clipboard and try again."
  fi
  echo -e "${CYAN}Key received:${R} ${API_KEY:0:6}********${API_KEY: -4}  (${#API_KEY} characters)"
  read -rp "Does that look right? (y/n) [y]: " CONFIRM_KEY
  CONFIRM_KEY=${CONFIRM_KEY:-y}
  if [[ ! "$CONFIRM_KEY" =~ ^[Yy] ]]; then
    fail "Re-run the script and paste the key again."
  fi

  info "Verifying API key..."
  TEST=$(api_call GET "/api/application/nodes")
  if echo "$TEST" | grep -qi '"error"\|Unauthenticated\|Unauthorized'; then
    fail "API key rejected by Panel. Double check the URL and key, then re-run."
  fi
  ok "API key accepted."

  # ---- Location ----
  LOCATIONS=$(api_call GET "/api/application/locations")
  if ! echo "$LOCATIONS" | jq empty >/dev/null 2>&1; then
    echo -e "${RED}Panel did not return valid JSON for GET /api/application/locations.${R}"
    echo "Raw response below (first 500 chars) — check your Panel URL / API key / nginx config:"
    echo "${LOCATIONS:0:500}"
    fail "Aborting: can't continue without a working API connection."
  fi
  LOC_COUNT=$(echo "$LOCATIONS" | jq '.data | length' 2>/dev/null || echo 0)
  LOC_ID=""
  if [ "$LOC_COUNT" -gt 0 ] 2>/dev/null; then
    echo "Existing locations:"
    echo "$LOCATIONS" | jq -r '.data[] | "  [\(.attributes.id)] \(.attributes.short) - \(.attributes.long)"'
    read -rp "Enter location ID to use, or press Enter to create a new one: " LOC_ID
  fi
  if [ -z "$LOC_ID" ]; then
    read -rp "New location short code [vm1]: " LOC_SHORT
    LOC_SHORT=${LOC_SHORT:-vm1}
    read -rp "New location description [Auto-created]: " LOC_DESC
    LOC_DESC=${LOC_DESC:-Auto-created}
    LOC_RESP=$(api_call POST "/api/application/locations" "{\"short\":\"${LOC_SHORT}\",\"long\":\"${LOC_DESC}\"}")
    if ! echo "$LOC_RESP" | jq empty >/dev/null 2>&1; then
      echo -e "${RED}Panel did not return valid JSON when creating the location.${R}"
      echo "Raw response below (first 800 chars):"
      echo "${LOC_RESP:0:800}"
      fail "Aborting."
    fi
    LOC_ID=$(echo "$LOC_RESP" | jq -r '.attributes.id // empty')
    if [ -z "$LOC_ID" ]; then
      echo -e "${RED}Panel response had no location ID. Full response:${R}"
      echo "$LOC_RESP" | jq .
      fail "Could not create location."
    fi
    ok "Location created (ID ${LOC_ID})"
  fi

  # ---- Node details ----
  echo
  echo -e "${B}--- Node reachability ---${R}"
  echo "If this VPS is behind the same provider's proxy/subdomain system you used"
  echo "before, set up an HTTPS forwarding subdomain pointing at port 8080 on this"
  echo "machine (same way as before), then enter that subdomain + port 443 here."
  echo "On a plain VPS with its own public IP, you can usually use the IP/domain"
  echo "directly with port 8080 over plain HTTP, or put a real cert in front."
  echo
  read -rp "Node name [node-1]: " NODE_NAME
  NODE_NAME=${NODE_NAME:-node-1}
  read -rp "FQDN Wings will be reached at (domain or subdomain): " NODE_FQDN
  read -rp "Use SSL? Must match how the Panel itself is served (y/n) [y]: " USE_SSL
  USE_SSL=${USE_SSL:-y}
  if [[ "$USE_SSL" =~ ^[Yy] ]]; then SCHEME="https"; else SCHEME="http"; fi
  read -rp "Daemon Port (the port reachable from outside, e.g. 443 or 8080) [8080]: " DAEMON_PORT
  DAEMON_PORT=${DAEMON_PORT:-8080}
  read -rp "Daemon SFTP Port [2022]: " DAEMON_SFTP
  DAEMON_SFTP=${DAEMON_SFTP:-2022}
  read -rp "Memory for servers in MiB [${REC_MEMORY_MB}]: " NODE_MEM
  NODE_MEM=${NODE_MEM:-$REC_MEMORY_MB}
  read -rp "Disk for servers in MiB [${REC_DISK_MB}]: " NODE_DISK
  NODE_DISK=${NODE_DISK:-$REC_DISK_MB}

  NODE_BODY=$(cat <<JSON
{
  "name": "${NODE_NAME}",
  "location_id": ${LOC_ID},
  "fqdn": "${NODE_FQDN}",
  "scheme": "${SCHEME}",
  "memory": ${NODE_MEM},
  "memory_overallocate": 0,
  "disk": ${NODE_DISK},
  "disk_overallocate": 0,
  "upload_size": 100,
  "daemon_sftp": ${DAEMON_SFTP},
  "daemon_listen": ${DAEMON_PORT},
  "behind_proxy": false,
  "public": true
}
JSON
)

  info "Creating node via API..."
  NODE_RESP=$(api_call POST "/api/application/nodes" "$NODE_BODY")
  if ! echo "$NODE_RESP" | jq empty >/dev/null 2>&1; then
    echo -e "${RED}Panel did not return valid JSON when creating the node.${R}"
    echo "Raw response below (first 800 chars):"
    echo "${NODE_RESP:0:800}"
    fail "Aborting."
  fi
  NODE_ID=$(echo "$NODE_RESP" | jq -r '.attributes.id // empty')
  if [ -z "$NODE_ID" ]; then
    echo -e "${RED}Panel response had no node ID. Full response:${R}"
    echo "$NODE_RESP" | jq .
    fail "Could not create node."
  fi
  ok "Node created (ID ${NODE_ID})"

  # ---- Allocation ----
  echo
  read -rp "Public IP for game server allocations (0.0.0.0 to bind all interfaces) [0.0.0.0]: " ALLOC_IP
  ALLOC_IP=${ALLOC_IP:-0.0.0.0}
  read -rp "IP Alias shown to players (your public IP/domain) [${NODE_FQDN}]: " ALLOC_ALIAS
  ALLOC_ALIAS=${ALLOC_ALIAS:-$NODE_FQDN}
  read -rp "Port range for game servers (e.g. 25565-25570) [25565-25570]: " ALLOC_PORTS
  ALLOC_PORTS=${ALLOC_PORTS:-25565-25570}

  info "Creating allocations..."
  ALLOC_BODY=$(cat <<JSON
{
  "ip": "${ALLOC_IP}",
  "alias": "${ALLOC_ALIAS}",
  "ports": ["${ALLOC_PORTS}"]
}
JSON
)
  ALLOC_RESP=$(api_call POST "/api/application/nodes/${NODE_ID}/allocations" "$ALLOC_BODY")
  if echo "$ALLOC_RESP" | jq empty >/dev/null 2>&1 && echo "$ALLOC_RESP" | jq -e '.errors' >/dev/null 2>&1; then
    echo -e "${YELLOW}Panel reported an issue creating allocations:${R}"
    echo "$ALLOC_RESP" | jq .
    warn "Continuing anyway — you can add allocations manually in the Panel later."
  else
    ok "Allocations created for ${ALLOC_PORTS}"
  fi

  # ---- Fetch the real Wings config straight from the Panel ----
  info "Fetching Wings configuration from Panel..."
  CONFIG_YAML=$(api_call GET "/api/application/nodes/${NODE_ID}/configuration")
  if [ -z "$CONFIG_YAML" ] || echo "$CONFIG_YAML" | grep -qi '"errors"\|<html'; then
    echo -e "${RED}Could not fetch a valid node configuration. Raw response:${R}"
    echo "${CONFIG_YAML:0:800}"
    fail "Aborting."
  fi
  # The Panel's configuration endpoint returns a plain JSON object when asked
  # with Accept: application/json (which api_call always sends). Wings' YAML
  # parser cannot read that directly -- JSON escapes like "\/" are invalid in
  # YAML ("found unknown escape character"). Detect this and properly convert
  # the JSON into real YAML before writing it out.
  FIRST_CHAR="${CONFIG_YAML:0:1}"
  if [ "$FIRST_CHAR" == "\"" ]; then
    # Rare case: Panel wrapped the YAML text itself inside a JSON string.
    info "Panel returned the config as a JSON-wrapped string — unwrapping it..."
    CONFIG_YAML=$(echo "$CONFIG_YAML" | jq -r '.')
  elif echo "$CONFIG_YAML" | jq -e 'type == "object"' >/dev/null 2>&1; then
    # Common case: Panel returned a genuine JSON object. Convert to real YAML.
    info "Panel returned the config as JSON — converting it to real YAML..."
    if ! python3 -c "import yaml" >/dev/null 2>&1; then
      run_task "Installing python3-yaml (needed to convert config to YAML)" sudo apt install -y python3-yaml
    fi
    CONFIG_YAML=$(echo "$CONFIG_YAML" | python3 -c "import sys, json, yaml; print(yaml.dump(json.load(sys.stdin), default_flow_style=False, sort_keys=False))")
    if [ -z "$CONFIG_YAML" ]; then
      fail "Failed to convert the Panel's JSON config into YAML."
    fi
  fi

  # ---- Install Docker + Wings binary ----
  if ! command -v docker >/dev/null 2>&1; then
    run_task "Installing Docker" bash -c "curl -sSL https://get.docker.com/ | sudo bash"
  fi
  run_task "Enabling Docker" sudo systemctl enable --now docker

  sudo mkdir -p /etc/pterodactyl /var/run/wings /var/log/pterodactyl

  if [ ! -f /usr/local/bin/wings ]; then
    run_task "Downloading Wings" bash -c "sudo curl -sL -o /usr/local/bin/wings https://github.com/pterodactyl/wings/releases/latest/download/wings_linux_amd64 && sudo chmod +x /usr/local/bin/wings"
  else
    ok "Wings binary already present"
  fi

  echo "$CONFIG_YAML" | sudo tee /etc/pterodactyl/config.yml > /dev/null

  # ---- Safety fixes (lessons learned), applied via the robust Python fixer ----
  # yaml.safe_load parses JSON just fine too, so this one step handles both the
  # "Panel returned raw JSON" escape-character crash AND the allowed_origins
  # null/missing/empty inconsistency, in a single idempotent pass.
  REMOTE_OVERRIDE=""
  if [ "${API_USED_FALLBACK:-0}" == "1" ]; then
    REMOTE_OVERRIDE="http://127.0.0.1"
    warn "The Panel domain appears to sit behind a bot-challenge proxy that blocks"
    warn "automated requests. Setting Wings' 'remote' to http://127.0.0.1 so Wings"
    warn "can always reach the Panel directly (bypassing that proxy)."
  fi
  apply_wings_config_fix "${PANEL_URL}" "${REMOTE_OVERRIDE}"

  sudo tee /etc/systemd/system/wings.service > /dev/null <<'EOF'
[Unit]
Description=Pterodactyl Wings Daemon
After=docker.service
Requires=docker.service
PartOf=docker.service

[Service]
User=root
WorkingDirectory=/etc/pterodactyl
LimitNOFILE=4096
PIDFile=/var/run/wings/daemon.pid
ExecStart=/usr/local/bin/wings
Restart=on-failure
StartLimitInterval=180
StartLimitBurst=30
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF

  run_task "Starting Wings" bash -c "sudo systemctl daemon-reload && sudo systemctl enable --now wings"
  sleep 2
  sudo systemctl status wings --no-pager | head -6

  echo
  ok "Wings + Node + Allocation fully set up — nothing left to do in the Panel UI."
  echo -e "${B}======================================================${R}"
  echo "  Node ID:        ${NODE_ID}"
  echo "  FQDN:           ${SCHEME}://${NODE_FQDN}:${DAEMON_PORT}"
  echo "  SFTP port set:  ${DAEMON_SFTP}  (make sure this is actually reachable"
  echo "                  from outside if you plan to use SFTP directly)"
  echo -e "${B}======================================================${R}"
  warn "If ${NODE_FQDN}:${DAEMON_PORT} isn't actually what reaches this machine's"
  warn "port 8080 from the internet, fix the Node's FQDN/Daemon Port in the Panel"
  warn "(Admin -> Nodes -> ${NODE_NAME} -> Settings) to match your real setup."
}

# ------------------------------------------------------------
# Option 3: Restart everything
# ------------------------------------------------------------
# ------------------------------------------------------------
# Option 7: Diagnose & Auto-Fix Node (run this any time it shows offline)
# ------------------------------------------------------------
diagnose_and_fix() {
  echo -e "${B}=== Diagnose & Auto-Fix Node ===${R}"
  if [ ! -f /etc/pterodactyl/config.yml ]; then
    fail "No Wings config found on this machine (/etc/pterodactyl/config.yml missing). Install Wings first."
  fi

  read -rp "Panel URL (e.g. https://panel.example.com): " PANEL_URL
  PANEL_URL="${PANEL_URL%/}"

  info "Checking if the Panel's own public domain is reachable directly (not behind a challenge/proxy that blocks non-browser requests)..."
  PANEL_TEST=$(curl -sS -m 8 "${PANEL_URL}/" 2>/dev/null)
  REMOTE_OVERRIDE=""
  if ! echo "$PANEL_TEST" | grep -qi "pterodactyl\|csrf-token\|<!doctype html"; then
    warn "The Panel's public domain didn't return a normal Panel page from here."
    warn "This usually means a provider-side bot-challenge/proxy is in the way for"
    warn "non-browser requests (this is harmless for real visitors using a browser)."
    read -rp "Make Wings talk to the Panel via 127.0.0.1 instead, to bypass that? (y/n) [y]: " BYPASS
    BYPASS=${BYPASS:-y}
    if [[ "$BYPASS" =~ ^[Yy] ]]; then
      REMOTE_OVERRIDE="http://127.0.0.1"
    fi
  else
    ok "Panel domain looks directly reachable."
  fi

  apply_wings_config_fix "${PANEL_URL}" "${REMOTE_OVERRIDE}"

  info "Restarting Wings..."
  sudo systemctl restart wings
  sleep 3
  local pid1 pid2
  pid1=$(systemctl show -p MainPID wings | cut -d= -f2)
  sleep 4
  pid2=$(systemctl show -p MainPID wings | cut -d= -f2)

  if [ "$pid1" != "0" ] && [ "$pid1" == "$pid2" ] && systemctl is-active --quiet wings; then
    ok "Wings is running and stable (PID ${pid2} unchanged over 4s -- not crash-looping)."
  else
    echo -e "${RED}Wings is still restarting/crashing. Recent logs:${R}"
    sudo journalctl -u wings -n 20 --no-pager
    fail "Fix did not fully resolve it -- see the logs above for the real error."
  fi

  LOCAL_CODE=$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:8080/api/system)
  echo -e "  Local Wings API check: ${CYAN}${LOCAL_CODE}${R} (401 or 200 = good, anything else/empty = bad)"

  echo
  echo -e "${B}If the node STILL shows a red/offline indicator in the Panel after this:${R}"
  echo "  - Open the Panel's Node page in your browser, press F12 -> Console, refresh,"
  echo "    and look for a red error (Mixed Content / CORS / WebSocket / 502, etc.)"
  echo "    That exact error tells you precisely what's still blocking it."
  echo "  - If your provider's dashboard lets you forward a public port/subdomain to"
  echo "    this machine, double check the Node's FQDN/Daemon Port in the Panel"
  echo "    actually match whatever forwards to Wings' internal port 8080 -- and that"
  echo "    the PANEL's own domain still forwards to port 80, not 8080."
}

# ------------------------------------------------------------
# Option 8: Install self-healing watchdog (auto-fixes + restarts Wings
# on its own if it ever drifts out of a healthy state again later)
# ------------------------------------------------------------
install_selfheal() {
  echo -e "${B}=== Install self-healing watchdog ===${R}"
  if [ ! -f /etc/pterodactyl/config.yml ]; then
    fail "No Wings config found on this machine. Install Wings first."
  fi
  read -rp "Panel URL to keep allowed_origins/remote correct for: " PANEL_URL
  PANEL_URL="${PANEL_URL%/}"
  ensure_python_yaml

  echo -e " \033[38;5;240mNote: this checks every 5 minutes, but it only ever restarts Wings when\033[0m"
  echo -e " \033[38;5;240msomething is actually wrong (not running, or config genuinely drifted).\033[0m"
  echo -e " \033[38;5;240mA healthy node is left completely alone -- no needless restarts.\033[0m"
  echo

  sudo tee /usr/local/bin/wings-selfheal.sh > /dev/null <<EOF
#!/bin/bash
# Auto-generated by pterodactyl-manager.sh -- made by rafi.cs
#
# Runs every 5 minutes via cron. On EVERY run it only ever does one of:
#   (a) nothing at all        -- if Wings is already healthy, this is a no-op
#   (b) restart Wings         -- only if Wings isn't actually running, or if
#                                 the config genuinely needed a real fix
# It never restarts a healthy, already-correct node "just because" the timer
# fired -- the comparison below is a real semantic diff of the config, not a
# raw text diff, so harmless formatting differences never trigger a restart.
PANEL_URL="${PANEL_URL}"
LOG=/var/log/wings-selfheal.log
NEED_RESTART=0

log() { echo "\$(date '+%F %T'): \$1" >> "\$LOG"; }

# ---- 1. Is Wings even running? ----
if ! systemctl is-active --quiet wings; then
  log "wings is not running -- will restart"
  NEED_RESTART=1
fi

# ---- 2. Does the config actually need correcting? (semantic compare) ----
CHANGED=\$(python3 - "\$PANEL_URL" <<'PYEOF'
import sys, os, yaml

panel_origin = sys.argv[1]
path = "/etc/pterodactyl/config.yml"

with open(path) as f:
    original = yaml.safe_load(f) or {}

import copy
fixed = copy.deepcopy(original)

api = fixed.setdefault("api", {})
api["port"] = 8080

ssl = api.setdefault("ssl", {})
cert = ssl.get("cert"); key = ssl.get("key")
has_real_cert = bool(cert) and bool(key) and os.path.isfile(cert) and os.path.isfile(key)
if not has_real_cert:
    ssl["enabled"] = False

system = fixed.setdefault("system", {})
sftp = system.setdefault("sftp", {})
sftp["bind_port"] = 2022

origins = fixed.get("allowed_origins")
if not isinstance(origins, list):
    origins = []
if panel_origin and panel_origin not in origins:
    origins.append(panel_origin)
fixed["allowed_origins"] = origins

# Semantic comparison: did anything MEANINGFUL actually change?
if fixed == original:
    print("NO")
else:
    with open(path, "w") as f:
        yaml.dump(fixed, f, default_flow_style=False, sort_keys=False)
    print("YES")
PYEOF
)

if [ "\$CHANGED" == "YES" ]; then
  log "config had a real problem (ssl/port/allowed_origins) -- corrected it"
  NEED_RESTART=1
fi

# ---- 3. Only restart if something above actually needed it ----
if [ "\$NEED_RESTART" == "1" ]; then
  systemctl restart wings
  log "restarted wings"
fi
EOF

  sudo chmod +x /usr/local/bin/wings-selfheal.sh

  ( sudo crontab -l 2>/dev/null | grep -v 'wings-selfheal.sh' ; \
    echo "*/5 * * * * /usr/local/bin/wings-selfheal.sh" ) | sudo crontab -

  ok "Self-heal watchdog installed."
  echo "  Checks every 5 min, but only acts (and only logs) when something's"
  echo "  actually broken -- a healthy node sees zero restarts and zero log lines."
  echo "  Script:  /usr/local/bin/wings-selfheal.sh"
  echo "  Log:     /var/log/wings-selfheal.log"
  echo "  Remove:  sudo crontab -e   (delete the wings-selfheal.sh line)"
}

restart_all() {
  echo -e "${B}=== Restarting services ===${R}"
  for svc in nginx mariadb redis-server php8.3-fpm wings docker; do
    if systemctl list-unit-files | grep -q "^${svc}.service"; then
      run_task "Restarting ${svc}" sudo systemctl restart "${svc}"
    else
      warn "${svc} not installed, skipping"
    fi
  done
  ok "Done. Run 'sudo systemctl status wings --no-pager' if the node still shows offline."
}

# ------------------------------------------------------------
# Option 4: Requirements only
# ------------------------------------------------------------
requirements_only() {
  install_requirements
}

# ------------------------------------------------------------
# Option 5: Manual Wings config paste (fallback, no API key needed)
# ------------------------------------------------------------
install_wings_manual() {
  echo -e "${B}=== Wings Installation (manual config paste) ===${R}"
  if ! command -v docker >/dev/null 2>&1; then
    run_task "Installing Docker" bash -c "curl -sSL https://get.docker.com/ | sudo bash"
  fi
  run_task "Enabling Docker" sudo systemctl enable --now docker
  sudo mkdir -p /etc/pterodactyl /var/run/wings /var/log/pterodactyl
  if [ ! -f /usr/local/bin/wings ]; then
    run_task "Downloading Wings" bash -c "sudo curl -sL -o /usr/local/bin/wings https://github.com/pterodactyl/wings/releases/latest/download/wings_linux_amd64 && sudo chmod +x /usr/local/bin/wings"
  fi

  echo "Create the Node manually in the Panel first (Admin -> Nodes -> Create New),"
  echo "then paste its config.yml (from the Node's Configuration tab) below."
  echo "Press Ctrl+D on an empty line when done:"
  RAW_CONFIG=$(cat)
  read -rp "Panel URL (for allowed_origins): " PANEL_URL

  echo "$RAW_CONFIG" | sudo tee /etc/pterodactyl/config.yml > /dev/null
  apply_wings_config_fix "${PANEL_URL}" ""

  sudo tee /etc/systemd/system/wings.service > /dev/null <<'EOF'
[Unit]
Description=Pterodactyl Wings Daemon
After=docker.service
Requires=docker.service
PartOf=docker.service

[Service]
User=root
WorkingDirectory=/etc/pterodactyl
LimitNOFILE=4096
PIDFile=/var/run/wings/daemon.pid
ExecStart=/usr/local/bin/wings
Restart=on-failure
StartLimitInterval=180
StartLimitBurst=30
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
  run_task "Starting Wings" bash -c "sudo systemctl daemon-reload && sudo systemctl enable --now wings"
  sleep 2
  sudo systemctl status wings --no-pager | head -6
  ok "Wings installation complete."
}

# ------------------------------------------------------------
# Menu
# ------------------------------------------------------------
main_menu() {
  banner
  echo -e "  \033[1;38;5;51m── Setup ──────────────────────────────────${R}"
  echo -e "   \033[1;37m1)\033[0m Install Panel \033[38;5;240m(full setup, asks for your details)${R}"
  echo -e "   \033[1;37m2)\033[0m Install Wings \033[1;32m— fully automated\033[0m \033[38;5;240m(builds Location/Node/Allocation via API)${R}"
  echo -e "   \033[1;37m3)\033[0m Install Wings \033[38;5;240m— manual (paste config.yml yourself, no API key)${R}"
  echo
  echo -e "  \033[1;38;5;214m── Fix & Maintain ─────────────────────────${R}"
  echo -e "   \033[1;37m4)\033[0m Diagnose & Auto-Fix Node \033[38;5;240m(node showing offline? run this)${R}"
  echo -e "   \033[1;37m5)\033[0m Install self-healing watchdog \033[38;5;240m(auto-fixes on its own, every 5 min)${R}"
  echo
  echo -e "  \033[1;38;5;245m── Utility ────────────────────────────────${R}"
  echo -e "   \033[1;37m6)\033[0m Restart Panel + Wings services"
  echo -e "   \033[1;37m7)\033[0m Install requirements only \033[38;5;240m(PHP, MariaDB, Nginx, Redis, Docker)${R}"
  echo -e "   \033[1;37m8)\033[0m Exit"
  echo
  read -rp "  Choose an option [1-8]: " choice

  case "$choice" in
    1) install_panel ;;
    2) install_wings ;;
    3) install_wings_manual ;;
    4) diagnose_and_fix ;;
    5) install_selfheal ;;
    6) restart_all ;;
    7) requirements_only ;;
    8) exit 0 ;;
    *) fail "Invalid option" ;;
  esac
}

require_root
main_menu
