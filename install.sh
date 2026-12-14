#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Miracle Cloud full-stack installer for Ubuntu and Debian VPS hosts.
#
# What it does:
#   1. checks the OS, architecture and permissions
#   2. installs Node.js, PostgreSQL, QEMU, cloud-init image tools and PM2
#   3. creates an unprivileged service user and the directory layout
#   4. writes /etc/miracle-cloud/miracle.env with generated secrets
#   5. builds the API, worker, host agent and web panel
#   6. applies database migrations
#   7. installs the privileged host agent as a systemd service
#   8. starts the API and worker under PM2
#   9. runs health checks and prints the result
#
# It never deletes existing VMs, disks, databases or configuration. Re-running
# it upgrades the application in place.
# ---------------------------------------------------------------------------
set -euo pipefail

APP_NAME="miracle-cloud"
APP_DIR="/opt/miracle-cloud"
DATA_DIR="/var/lib/miracle-cloud"
IMAGE_DIR="/var/lib/miracle-cloud/images"
CONF_DIR="/etc/miracle-cloud"
ENV_FILE="$CONF_DIR/miracle.env"
LOG_DIR="/var/log/miracle-cloud"
APP_USER="miracle"
DB_NAME="miracle"
DB_USER="miracle"
PANEL_PORT="${PANEL_PORT:-3000}"

SOURCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOTAL_STEPS=9
STEP=0

log()  { printf '\033[38;5;48m==>\033[0m %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[33m[warning]\033[0m %s\n' "$*"; }
fail() { printf '\033[31m[error]\033[0m %s\n' "$*" >&2; exit 1; }
step() { STEP=$((STEP + 1)); printf '\n\033[1m[%d/%d] %s\033[0m\n' "$STEP" "$TOTAL_STEPS" "$*"; }

on_error() {
  local line="$1"
  printf '\n\033[31mInstallation stopped at line %s.\033[0m\n' "$line" >&2
  printf 'Nothing was deleted. Review the message above, fix the cause, then run install.sh again.\n' >&2
  printf 'Existing VM disks in %s were not touched.\n' "$DATA_DIR" >&2
  exit 1
}
trap 'on_error $LINENO' ERR

# ---------------------------------------------------------------------------
step "Checking the host"
# ---------------------------------------------------------------------------
[ "$(id -u)" -eq 0 ] || fail "Run this installer as root (sudo ./install.sh)."
[ -f /etc/os-release ] || fail "Cannot identify the operating system (/etc/os-release is missing)."
# shellcheck disable=SC1091
. /etc/os-release
case "${ID:-}" in
  ubuntu|debian) info "Detected ${PRETTY_NAME:-$ID}" ;;
  *) fail "Unsupported distribution '${ID:-unknown}'. Use Ubuntu 22.04/24.04 or Debian 12/13." ;;
esac
ARCH="$(uname -m)"
[ "$ARCH" = "x86_64" ] || fail "This installer supports x86_64 hosts only (found $ARCH)."
[ -d /run/systemd/system ] || fail "systemd is required to run the host agent service."
TOTAL_MEM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
TOTAL_DISK_GB=$(df -BG --output=avail /var 2>/dev/null | tail -1 | tr -dc '0-9')
info "CPU cores: $(nproc) · memory: ${TOTAL_MEM_MB} MB · free disk on /var: ${TOTAL_DISK_GB:-unknown} GB"
if [ "${TOTAL_MEM_MB:-0}" -lt 1800 ]; then
  warn "Less than 2 GB RAM. The panel works, but guests need memory that is not in use by the host."
fi
info "Existing VM data in $DATA_DIR is preserved."

EXISTING=0
[ -f "$ENV_FILE" ] && EXISTING=1

# ---------------------------------------------------------------------------
step "Installing operating system packages"
# ---------------------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
PACKAGES=(ca-certificates curl gnupg git postgresql postgresql-contrib qemu-system-x86 qemu-utils cloud-image-utils genisoimage iproute2 iptables openssl)
log "Installing: ${PACKAGES[*]}"
apt-get install -y -qq "${PACKAGES[@]}" >/dev/null

if ! command -v node >/dev/null 2>&1 || [ "$(node -p 'process.versions.node.split(".")[0]')" -lt 20 ]; then
  log "Installing Node.js 22 LTS from NodeSource"
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main" \
    > /etc/apt/sources.list.d/nodesource.list
  apt-get update -qq
  apt-get install -y -qq nodejs >/dev/null
fi
info "Node.js $(node -v), npm $(npm -v)"

if ! command -v pm2 >/dev/null 2>&1; then
  log "Installing PM2"
  npm install -g pm2 >/dev/null
fi
info "PM2 $(pm2 -v)"

QEMU_BIN="$(command -v qemu-system-x86_64 || true)"
QEMU_IMG="$(command -v qemu-img || true)"
[ -n "$QEMU_BIN" ] || fail "qemu-system-x86_64 is still missing after installation."
info "QEMU: $QEMU_BIN ($("$QEMU_BIN" --version | head -1))"

KVM_STATUS="unavailable"
KVM_REASON="/dev/kvm is missing: this provider blocks nested virtualisation."
if [ -e /dev/kvm ]; then
  if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    "$QEMU_BIN" -accel kvm -machine none -nodefaults -display none -S -qmp stdio </dev/null >/dev/null 2>/tmp/kvm-probe.log &
    PROBE_PID=$!
    sleep 2
    if kill -0 "$PROBE_PID" 2>/dev/null; then
      KVM_STATUS="available"
      KVM_REASON=""
    else
      KVM_REASON="$(head -1 /tmp/kvm-probe.log 2>/dev/null || echo 'QEMU could not initialise KVM')"
    fi
    kill "$PROBE_PID" 2>/dev/null || true
    wait "$PROBE_PID" 2>/dev/null || true
  else
    KVM_REASON="/dev/kvm exists but is not readable and writable by root."
  fi
fi
if [ "$KVM_STATUS" = "available" ]; then
  info "KVM acceleration: available (verified by a QEMU probe)"
else
  warn "KVM acceleration: not available. $KVM_REASON"
  warn "VMs will use QEMU software emulation (TCG): functional, but much slower."
fi

# ---------------------------------------------------------------------------
step "Creating the service user and directories"
# ---------------------------------------------------------------------------
if ! id "$APP_USER" >/dev/null 2>&1; then
  useradd --system --create-home --home-dir "/home/$APP_USER" --shell /usr/sbin/nologin "$APP_USER"
  info "Created system user $APP_USER"
fi
install -d -m 0750 -o "$APP_USER" -g "$APP_USER" "$DATA_DIR" "$IMAGE_DIR" "$LOG_DIR"
install -d -m 0750 -o root -g "$APP_USER" "$CONF_DIR"
install -d -m 0755 "$APP_DIR"
info "Data: $DATA_DIR · configuration: $CONF_DIR · logs: $LOG_DIR"

# ---------------------------------------------------------------------------
step "Configuring PostgreSQL"
# ---------------------------------------------------------------------------
systemctl enable --now postgresql >/dev/null
DB_PASSWORD=""
if [ "$EXISTING" -eq 1 ] && grep -q '^DATABASE_URL=' "$ENV_FILE"; then
  log "Existing environment found. Reusing the current DATABASE_URL."
  DB_PASSWORD="$(grep '^DATABASE_URL=' "$ENV_FILE" | sed -E 's#.*://[^:]+:([^@]+)@.*#\1#')"
  BACKUP_ENV="$CONF_DIR/backups/miracle.env.$(date +%Y%m%d%H%M%S)"
  install -d -m 0750 "$CONF_DIR/backups"
  cp "$ENV_FILE" "$BACKUP_ENV"
  chmod 0600 "$BACKUP_ENV"
  info "Previous environment backed up to $BACKUP_ENV"
else
  DB_PASSWORD="$(openssl rand -hex 24)"
fi

if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='$DB_USER'" | grep -q 1; then
  sudo -u postgres psql -v ON_ERROR_STOP=1 -c "CREATE ROLE $DB_USER LOGIN PASSWORD '$DB_PASSWORD';" >/dev/null
  info "Created database role $DB_USER"
else
  sudo -u postgres psql -v ON_ERROR_STOP=1 -c "ALTER ROLE $DB_USER PASSWORD '$DB_PASSWORD';" >/dev/null
  info "Updated the password for $DB_USER"
fi
if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='$DB_NAME'" | grep -q 1; then
  sudo -u postgres createdb -O "$DB_USER" "$DB_NAME"
  info "Created database $DB_NAME"
else
  info "Database $DB_NAME already exists (data preserved)"
fi

# ---------------------------------------------------------------------------
step "Writing the environment file"
# ---------------------------------------------------------------------------
PANEL_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
PUBLIC_URL="${PUBLIC_URL:-http://${PANEL_IP:-127.0.0.1}:$PANEL_PORT}"

if [ "$EXISTING" -eq 0 ]; then
  SESSION_SECRET="$(openssl rand -hex 32)"
  BOOTSTRAP_SECRET="$(openssl rand -hex 24)"
  AGENT_TOKEN="$(openssl rand -hex 32)"
  cat > "$ENV_FILE" <<EOF
# Miracle Cloud environment — generated by install.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ)
NODE_ENV=production
APP_URL=$PUBLIC_URL
API_PORT=$PANEL_PORT
API_HOST=0.0.0.0
DATABASE_URL=postgresql://$DB_USER:$DB_PASSWORD@127.0.0.1:5432/$DB_NAME?schema=public
SESSION_SECRET=$SESSION_SECRET
BOOTSTRAP_SECRET=$BOOTSTRAP_SECRET
HOST_AGENT_TOKEN=$AGENT_TOKEN
HOST_AGENT_PORT=7710
HOST_AGENT_HOST=127.0.0.1
MIRACLE_DATA_DIR=$DATA_DIR
IMAGE_CACHE_DIR=$IMAGE_DIR
QEMU_BINARY=$QEMU_BIN
QEMU_IMG_BINARY=$QEMU_IMG
QEMU_FORCE_TCG=0
NETWORK_MODE=nat
HOST_BRIDGE=
HOST_PUBLIC_INTERFACE=
GUEST_GATEWAY=10.10.0.1
GUEST_NETMASK=255.255.0.0
GUEST_DNS=1.1.1.1
VM_HEALTH_INTERVAL_MS=15000
WORKER_CONCURRENCY=2
JOB_POLL_INTERVAL_MS=2000
LOG_LEVEL=info
UBUNTU_2204_URL=https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.img
UBUNTU_2204_SHA256=
EOF
  chown root:"$APP_USER" "$ENV_FILE"
  chmod 0640 "$ENV_FILE"
  info "Wrote $ENV_FILE with new secrets"
else
  info "Keeping existing secrets in $ENV_FILE"
fi
# Always keep the paths in sync with this installation.
sed -i "s#^MIRACLE_DATA_DIR=.*#MIRACLE_DATA_DIR=$DATA_DIR#" "$ENV_FILE"
sed -i "s#^IMAGE_CACHE_DIR=.*#IMAGE_CACHE_DIR=$IMAGE_DIR#" "$ENV_FILE"
grep -q '^MIRACLE_DATA_DIR=' "$ENV_FILE" || echo "MIRACLE_DATA_DIR=$DATA_DIR" >> "$ENV_FILE"
grep -q '^IMAGE_CACHE_DIR=' "$ENV_FILE" || echo "IMAGE_CACHE_DIR=$IMAGE_DIR" >> "$ENV_FILE"

# ---------------------------------------------------------------------------
step "Copying the application"
# ---------------------------------------------------------------------------
if [ "$SOURCE_DIR" != "$APP_DIR" ]; then
  log "Copying files to $APP_DIR (node_modules, .git and local data excluded)"
  tar -C "$SOURCE_DIR" \
    --exclude='./node_modules' --exclude='./.git' --exclude='./.data' \
    --exclude='./apps/*/node_modules' --exclude='./apps/*/dist' \
    --exclude='./apps/web/dist' --exclude='./.env' \
    -cf - . | tar -C "$APP_DIR" -xf -
fi
chown -R "$APP_USER":"$APP_USER" "$APP_DIR"

# ---------------------------------------------------------------------------
step "Installing dependencies and building"
# ---------------------------------------------------------------------------
log "npm ci (this can take a few minutes)"
(cd "$APP_DIR" && sudo -u "$APP_USER" -H bash -lc 'npm ci --no-audit --no-fund')
log "Generating the Prisma client"
(cd "$APP_DIR" && sudo -u "$APP_USER" -H bash -lc 'npx prisma generate --schema apps/api/prisma/schema.prisma')
log "Building API, worker, agent and web panel"
(cd "$APP_DIR" && sudo -u "$APP_USER" -H bash -lc 'npm run build')
if [ -d "$APP_DIR/apps/web/dist" ]; then
  info "Web panel built: $APP_DIR/apps/web/dist"
else
  fail "The web panel build output is missing."
fi

# ---------------------------------------------------------------------------
step "Applying database migrations"
# ---------------------------------------------------------------------------
chmod 0750 "$APP_DIR"
chmod 0640 "$ENV_FILE"
# Prisma reads .env by convention; give the service user a private link.
if [ ! -e "$APP_DIR/.env" ]; then
  ln -s "$ENV_FILE" "$APP_DIR/.env"
fi
(cd "$APP_DIR" && sudo -u "$APP_USER" -H bash -lc 'npx prisma migrate deploy --schema apps/api/prisma/schema.prisma')

# ---------------------------------------------------------------------------
step "Installing the privileged host agent service"
# ---------------------------------------------------------------------------
AGENT_ENV_DIR="$CONF_DIR"
install -d -m 0755 "$CONF_DIR"
sed "s#/opt/miracle-cloud#$APP_DIR#g; s#/var/log/miracle-cloud#$LOG_DIR#g" \
  "$APP_DIR/infra/systemd/miracle-agent.service" > /etc/systemd/system/miracle-agent.service
systemctl daemon-reload
systemctl enable miracle-agent >/dev/null
systemctl restart miracle-agent

# ---------------------------------------------------------------------------
step "Starting the API and worker with PM2"
# ---------------------------------------------------------------------------
cd "$APP_DIR"
export MIRACLE_LOG_DIR="$LOG_DIR"
sudo -u "$APP_USER" -H env "PATH=$PATH" "MIRACLE_LOG_DIR=$LOG_DIR" \
  pm2 start infra/pm2/ecosystem.config.cjs --update-env >/dev/null
sudo -u "$APP_USER" -H env "PATH=$PATH" pm2 save >/dev/null
STARTUP_CMD="$(sudo -u "$APP_USER" -H env "PATH=$PATH" pm2 startup systemd -u "$APP_USER" --hp "/home/$APP_USER" 2>/dev/null | grep -E '^sudo|^env ' || true)"
if [ -n "$STARTUP_CMD" ]; then
  bash -c "$STARTUP_CMD" >/dev/null
  info "PM2 boot integration configured for user $APP_USER"
else
  warn "PM2 boot integration was not configured. Run 'pm2 startup' manually as $APP_USER."
fi

# ---------------------------------------------------------------------------
step "Health checks"
# ---------------------------------------------------------------------------
HEALTH_OK=0
for _ in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:$PANEL_PORT/api/v1/health" >/tmp/miracle-health.json 2>/dev/null; then
    HEALTH_OK=1
    break
  fi
  sleep 2
done
if [ "$HEALTH_OK" -eq 1 ]; then
  info "API health: $(cat /tmp/miracle-health.json)"
else
  warn "The API did not answer on port $PANEL_PORT within 60 seconds."
  warn "Inspect: pm2 logs miracle-api --lines 80"
fi
if systemctl is-active --quiet miracle-agent; then
  info "Host agent service: active"
else
  warn "Host agent service is not active: journalctl -u miracle-agent -n 50"
fi
if command -v pg_isready >/dev/null 2>&1 && pg_isready -q; then
  info "PostgreSQL: ready"
fi

cat <<EOF

────────────────────────────────────────────────────────────────────
 Miracle Cloud installation result
────────────────────────────────────────────────────────────────────
 Panel URL        ${PUBLIC_URL}
 First-run setup  open ${PUBLIC_URL}/setup
 Bootstrap secret $(grep '^BOOTSTRAP_SECRET=' "$ENV_FILE" | cut -d= -f2-)
 Environment      ${ENV_FILE}
 VM data          ${DATA_DIR}
 KVM              ${KVM_STATUS}${KVM_REASON:+ — $KVM_REASON}

 Next steps
   * Open the panel and create the owner account with the bootstrap secret.
   * Add an IPv4 pool: IPv4 pool → Add pool. Use a private range for NAT, or
     a provider-authorised public range for routed networking.
   * Add a DNS record / TLS reverse proxy if you expose the panel publicly.
   * Remove BOOTSTRAP_SECRET from ${ENV_FILE} after setup, then run:
       pm2 restart miracle-api

 Operations
   pm2 status                        pm2 logs miracle-api
   pm2 logs miracle-worker           systemctl status miracle-agent
   npm run db:migrate                (as $APP_USER, in $APP_DIR)
   systemctl restart miracle-agent   journalctl -u miracle-agent -f

 Firewall: this installer does not change firewall rules. Allow TCP ${PANEL_PORT}
 (or put a TLS proxy in front of it). Guest traffic on NAT needs no inbound
 rule; routed/bridged public addresses need provider routing.
────────────────────────────────────────────────────────────────────
EOF
