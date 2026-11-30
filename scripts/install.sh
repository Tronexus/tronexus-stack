#!/bin/bash
# =============================================================================
# TRONEXUS STACK — Installer
# =============================================================================
# Installs and configures the full Tronexus stack on Ubuntu 24.04 LTS.
# Run as root or with sudo.
#
# Usage (download first; the wizard is interactive):
#   curl -fsSL https://tronexus.dev/install.sh -o install.sh && sudo bash install.sh
#
# =============================================================================

set -e

TRONEXUS_DIR="/opt/tronexus"
REPO_URL="https://github.com/Tronexus/tronexus-stack.git"
LOG_FILE="/var/log/tronexus-install.log"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

log()   { echo -e "${GREEN}[OK]${NC} $1" | tee -a "$LOG_FILE"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1" | tee -a "$LOG_FILE"; }
error() { echo -e "${RED}[ERROR]${NC} $1" | tee -a "$LOG_FILE"; exit 1; }
info()  { echo -e "${CYAN}[INFO]${NC} $1" | tee -a "$LOG_FILE"; }
header(){ echo -e "\n${BOLD}${CYAN}=== $1 ===${NC}\n"; }

# Wizard input. Reads from the terminal so answers never come from a piped
# script body, and assigns with printf -v so quotes in a value can't break out.
prompt() {
    local var=$1
    local label=$2
    local default=$3
    local secret=$4
    local value

    if [ -n "$default" ] && [ "$secret" = "true" ]; then
        echo -ne "${CYAN}${label}${NC} [keep current]: "
    elif [ -n "$default" ]; then
        echo -ne "${CYAN}${label}${NC} [${default}]: "
    else
        echo -ne "${CYAN}${label}${NC}: "
    fi

    if [ "$secret" = "true" ]; then
        read -rs value < /dev/tty
        echo
    else
        read -r value < /dev/tty
    fi

    if [ -z "$value" ] && [ -n "$default" ]; then
        value="$default"
    fi
    printf -v "$var" '%s' "$value"
}

generate_secret() {
    openssl rand -hex 32
}

generate_short_secret() {
    openssl rand -hex 16
}

# =============================================================================
# PREFLIGHT
# =============================================================================
header "Tronexus Stack Installer"

if [ "$EUID" -ne 0 ]; then
    error "Please run as root or with sudo."
fi

OS=$(lsb_release -si 2>/dev/null || echo "unknown")
VER=$(lsb_release -sr 2>/dev/null || echo "0")

if [ "$OS" != "Ubuntu" ] || [ "$(echo "$VER < 24.0" | bc)" -eq 1 ]; then
    error "Tronexus requires Ubuntu 24.04 LTS. Detected: ${OS} ${VER}"
fi

log "Ubuntu 24.04 LTS confirmed"

RAM_GB=$(free -g | awk '/^Mem:/{print $2}')
if [ "$RAM_GB" -lt 12 ]; then
    warn "Detected ${RAM_GB}GB RAM. Tronexus recommends at least 15GB."
fi

DISK_FREE=$(df / | awk 'NR==2 {print int($4/1024/1024)}')
if [ "$DISK_FREE" -lt 50 ]; then
    warn "Only ${DISK_FREE}GB free disk space. Tronexus recommends at least 100GB free."
fi

# =============================================================================
# SYSTEM UPDATE
# =============================================================================
header "System Update"
info "Updating package lists..."
apt-get update -qq | tee -a "$LOG_FILE"
apt-get upgrade -y -qq | tee -a "$LOG_FILE"
apt-get install -y -qq curl git ufw fail2ban unattended-upgrades \
    apt-listchanges python3 python3-pip bc | tee -a "$LOG_FILE"
log "System packages updated"

# =============================================================================
# UBUNTU HARDENING
# =============================================================================
header "Ubuntu Security Hardening"

REAL_USER="${SUDO_USER:-$USER}"
STAMP=$(date +%Y%m%d-%H%M%S)

# SSH access questions come first: the firewall and fail2ban depend on the port.
CURRENT_SSH_PORT=$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}')
CURRENT_SSH_PORT="${CURRENT_SSH_PORT:-22}"
echo -e "Public SSH on port 22 draws constant brute-force traffic. A different port"
echo -e "(e.g. 2222) cuts that noise; forward the same port on your router.\n"
prompt SSH_PORT "SSH port" "$CURRENT_SSH_PORT" false
if ! [[ "$SSH_PORT" =~ ^[0-9]+$ ]] || [ "$SSH_PORT" -lt 1 ] || [ "$SSH_PORT" -gt 65535 ]; then
    error "Invalid SSH port: ${SSH_PORT}"
fi

# Password login is switched off below. Without an authorised key that locks
# the admin out, so stop and ask instead of finding out on the next login.
USER_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)
if [ -z "$USER_HOME" ] || ! grep -qsE '^(ssh-|ecdsa-|sk-)' "${USER_HOME}/.ssh/authorized_keys"; then
    warn "No SSH public key found in ${USER_HOME:-~${REAL_USER}}/.ssh/authorized_keys."
    warn "Password login will be disabled; without a key you can only log in on the console."
    prompt CONTINUE_NO_KEY "Continue anyway? [y/N]" "N" false
    case "${CONTINUE_NO_KEY,,}" in
        y|yes) warn "Continuing without an SSH key for ${REAL_USER}" ;;
        *)     error "Aborted. Add your key first: ssh-copy-id ${REAL_USER}@<this-server>" ;;
    esac
fi

# UFW firewall (opened for the new SSH port before sshd moves to it)
info "Configuring UFW firewall..."
ufw --force reset > /dev/null
ufw default deny incoming > /dev/null
ufw default allow outgoing > /dev/null
ufw allow "${SSH_PORT}/tcp" > /dev/null
ufw allow 80/tcp > /dev/null
ufw allow 443/tcp > /dev/null
ufw --force enable > /dev/null
log "UFW firewall enabled (SSH ${SSH_PORT}, HTTP, HTTPS only)"

# SSH hardening as a drop-in. sshd keeps the FIRST value it reads for a
# setting, and sshd_config includes sshd_config.d/*.conf at the top, so a
# drop-in like cloud-init's 50-cloud-init.conf ("PasswordAuthentication yes")
# silently beats anything written to sshd_config itself. 00-tronexus sorts first.
info "Hardening SSH configuration..."
SSH_DROPIN="/etc/ssh/sshd_config.d/00-tronexus-hardening.conf"
if ! grep -qE '^Include /etc/ssh/sshd_config.d/' /etc/ssh/sshd_config; then
    warn "/etc/ssh/sshd_config does not include sshd_config.d/; add 'Include /etc/ssh/sshd_config.d/*.conf' at the top"
fi
[ -f "$SSH_DROPIN" ] && cp "$SSH_DROPIN" "${SSH_DROPIN}.bak.${STAMP}"
cat > "$SSH_DROPIN" << SSHD
# Tronexus SSH hardening — generated by the installer on $(date)
# Sorted first in sshd_config.d so no later drop-in can override it.
Port ${SSH_PORT}
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
X11Forwarding no
MaxAuthTries 3
LoginGraceTime 20
AllowTcpForwarding no
ClientAliveInterval 300
ClientAliveCountMax 2
SSHD
chmod 644 "$SSH_DROPIN"

if ! sshd -t 2>> "$LOG_FILE"; then
    rm -f "$SSH_DROPIN"
    [ -f "${SSH_DROPIN}.bak.${STAMP}" ] && mv "${SSH_DROPIN}.bak.${STAMP}" "$SSH_DROPIN"
    error "sshd rejected the new configuration (see ${LOG_FILE}); SSH left unchanged."
fi

if [ "$SSH_PORT" != "$CURRENT_SSH_PORT" ]; then
    # Ubuntu 24.04 starts sshd via ssh.socket; a port change needs the socket
    # regenerated. Existing sessions stay connected.
    systemctl daemon-reload
    if systemctl is-active --quiet ssh.socket; then
        systemctl restart ssh.socket
    else
        systemctl restart ssh
    fi
    warn "SSH moved from port ${CURRENT_SSH_PORT} to ${SSH_PORT}. Keep this session open and test: ssh -p ${SSH_PORT} ${REAL_USER}@<this-server>"
else
    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
fi

# Verify what sshd actually enforces, not what we think we wrote.
EFFECTIVE=$(sshd -T 2>/dev/null)
if echo "$EFFECTIVE" | grep -qx 'passwordauthentication no' \
   && echo "$EFFECTIVE" | grep -qx 'permitrootlogin no'; then
    log "SSH hardened (port ${SSH_PORT}, keys only, no root login)"
else
    warn "SSH drop-in written but sshd -T does not show passwordauthentication/permitrootlogin 'no'. Check /etc/ssh/sshd_config.d/."
fi

# fail2ban. The jail watches ssh.service in the journal (Ubuntu's unit name;
# the stock filter looks for sshd.service). Localhost is ignored so the
# monitor's own SSH probe never bans the host.
info "Configuring fail2ban..."
[ -f /etc/fail2ban/jail.local ] && cp /etc/fail2ban/jail.local "/etc/fail2ban/jail.local.bak.${STAMP}"
cat > /etc/fail2ban/jail.local << F2B
# Tronexus fail2ban policy — generated by the installer on $(date)
[DEFAULT]
bantime  = 1h
findtime = 10m
maxretry = 5
backend  = systemd
ignoreip = 127.0.0.1/8 ::1

[sshd]
enabled      = true
port         = ${SSH_PORT}
journalmatch = _SYSTEMD_UNIT=ssh.service + _COMM=sshd
maxretry     = 3
bantime      = 1w
F2B
for override in /etc/fail2ban/jail.d/*.local; do
    [ -e "$override" ] && warn "fail2ban: ${override} is read after jail.local and may override it"
done
# A broken jail file makes fail2ban fail to start, silently, leaving SSH
# unprotected. Test the config and check the service actually runs.
if ! fail2ban-client -t >> "$LOG_FILE" 2>&1; then
    error "fail2ban configuration test failed (see ${LOG_FILE}). Previous file: /etc/fail2ban/jail.local.bak.${STAMP}"
fi
systemctl enable fail2ban > /dev/null 2>&1
systemctl restart fail2ban
sleep 2
if systemctl is-active --quiet fail2ban && fail2ban-client status sshd > /dev/null 2>&1; then
    log "fail2ban running, sshd jail active on port ${SSH_PORT}"
else
    error "fail2ban is not running after restart: SSH is unprotected. Check: journalctl -u fail2ban -n 50"
fi

# Automatic OS updates (policy written after the wizard, see "OS Update Policy")
info "Enabling unattended-upgrades..."
cat > /etc/apt/apt.conf.d/20auto-upgrades << 'APT'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
APT
# Never overwrite the packaged 50unattended-upgrades: site policy lives in
# 52-tronexus (parsed later, so it overrides). Restore the packaged file if an
# earlier Tronexus install replaced it.
PACKAGED_UU="/usr/share/unattended-upgrades/50unattended-upgrades"
if [ -f "$PACKAGED_UU" ] && ! cmp -s "$PACKAGED_UU" /etc/apt/apt.conf.d/50unattended-upgrades; then
    if grep -q '^Unattended-Upgrade::Automatic-Reboot "false";$' /etc/apt/apt.conf.d/50unattended-upgrades 2>/dev/null \
       && [ "$(wc -l < /etc/apt/apt.conf.d/50unattended-upgrades)" -lt 15 ]; then
        cp "$PACKAGED_UU" /etc/apt/apt.conf.d/50unattended-upgrades
        info "Restored packaged 50unattended-upgrades (was replaced by a previous install)"
    fi
fi
systemctl enable unattended-upgrades > /dev/null 2>&1 || true
log "unattended-upgrades enabled"

# sysctl hardening
info "Applying sysctl hardening..."
cat > /etc/sysctl.d/99-tronexus-hardening.conf << 'SYSCTL'
# Network hardening
net.ipv4.ip_forward = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.all.log_martians = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.tcp_syncookies = 1
net.ipv6.conf.all.accept_redirects = 0

# Memory hardening
kernel.randomize_va_space = 2
kernel.dmesg_restrict = 1
kernel.kptr_restrict = 2
SYSCTL
sysctl --system > /dev/null
log "sysctl hardening applied"

log "Ubuntu hardening complete"

# =============================================================================
# DOCKER
# =============================================================================
header "Docker Installation"

if command -v docker &> /dev/null; then
    DOCKER_VERSION=$(docker --version)
    log "Docker already installed: ${DOCKER_VERSION}"
else
    info "Installing Docker..."
    curl -fsSL https://get.docker.com | sh >> "$LOG_FILE" 2>&1
    systemctl enable docker > /dev/null
    systemctl start docker > /dev/null
    log "Docker installed"
fi

# Add current user to docker group if not root (docker group = root-equivalent)
if [ "$REAL_USER" != "root" ]; then
    usermod -aG docker "$REAL_USER"
    log "Added ${REAL_USER} to docker group"
fi

# =============================================================================
# CLONE REPOSITORY
# =============================================================================
header "Tronexus Stack Setup"

if [ -d "$TRONEXUS_DIR/.git" ]; then
    info "Tronexus directory exists, pulling latest..."
    git -C "$TRONEXUS_DIR" pull >> "$LOG_FILE" 2>&1
else
    info "Cloning Tronexus stack..."
    git clone "$REPO_URL" "$TRONEXUS_DIR" >> "$LOG_FILE" 2>&1
fi

TRONEXUS_VERSION=$(cat "${TRONEXUS_DIR}/VERSION" 2>/dev/null || echo "unknown")
log "Tronexus stack v${TRONEXUS_VERSION} cloned to ${TRONEXUS_DIR}"

# =============================================================================
# CONFIGURATION WIZARD
# =============================================================================
header "Configuration Wizard"

echo -e "Let's configure your Tronexus stack."
echo -e "Press ${BOLD}Enter${NC} to accept defaults where shown.\n"

# Re-run safety: an existing .env supplies the defaults, and its secrets are
# KEPT. Regenerating them would lock the stack out of its own data (Postgres
# password vs. the existing volume, n8n encryption key vs. stored credentials).
# The file is parsed, not sourced.
ENV_FILE="${TRONEXUS_DIR}/.env"
declare -A OLD=()
if [ -f "$ENV_FILE" ]; then
    while IFS='=' read -r k v; do
        [[ "$k" =~ ^[A-Z_][A-Z0-9_]*$ ]] && OLD[$k]="$v"
    done < "$ENV_FILE"
    info "Existing configuration found: current values are the defaults, secrets are kept"
fi
old() { echo "${OLD[$1]:-$2}"; }
keep_or_generate() {  # VAR generator label
    if [ -n "${OLD[$1]}" ]; then
        printf -v "$1" '%s' "${OLD[$1]}"
    else
        printf -v "$1" '%s' "$($2)"
        info "Generated $3"
    fi
}

# General
prompt TRONEXUS_DOMAIN "Your domain (e.g. example.com)" "$(old TRONEXUS_DOMAIN)" false
prompt TZ "Timezone" "$(old TZ Europe/Amsterdam)" false

# Postgres
prompt POSTGRES_USER "Postgres username" "$(old POSTGRES_USER tronexus)" false
prompt POSTGRES_PASSWORD "Postgres password (leave blank to generate)" "$(old POSTGRES_PASSWORD)" true
if [ -z "$POSTGRES_PASSWORD" ]; then
    POSTGRES_PASSWORD=$(generate_secret)
    info "Generated Postgres password"
fi
POSTGRES_DB="$(old POSTGRES_DB tronexus)"

# Auth API
prompt AUTH_GOOGLE_CLIENT_ID "Google OAuth Client ID" "$(old AUTH_GOOGLE_CLIENT_ID)" false
prompt AUTH_GOOGLE_CLIENT_SECRET "Google OAuth Client Secret" "$(old AUTH_GOOGLE_CLIENT_SECRET)" true
keep_or_generate AUTH_JWT_SECRET generate_secret "JWT secret"
AUTH_APP_ID="$(old AUTH_APP_ID)"

# LiteLLM, Open WebUI, n8n
keep_or_generate LITELLM_MASTER_KEY generate_short_secret "LiteLLM master key"
keep_or_generate WEBUI_SECRET_KEY generate_secret "WebUI secret key"
keep_or_generate N8N_ENCRYPTION_KEY generate_short_secret "n8n encryption key"

# pgAdmin
prompt PGADMIN_DEFAULT_EMAIL "pgAdmin admin email" "$(old PGADMIN_DEFAULT_EMAIL "admin@${TRONEXUS_DOMAIN}")" false
prompt PGADMIN_DEFAULT_PASSWORD "pgAdmin admin password (leave blank to generate)" "$(old PGADMIN_DEFAULT_PASSWORD)" true
if [ -z "$PGADMIN_DEFAULT_PASSWORD" ]; then
    PGADMIN_DEFAULT_PASSWORD=$(generate_short_secret)
    info "Generated pgAdmin password"
fi

# Monitoring
echo ""
info "Monitoring (optional — press Enter to skip)"
prompt TELEGRAM_BOT_TOKEN "Telegram bot token" "$(old TELEGRAM_BOT_TOKEN)" true
prompt TELEGRAM_CHAT_ID "Telegram chat ID" "$(old TELEGRAM_CHAT_ID)" false

# Remote inference
echo ""
prompt INFERENCE_HOST "Remote inference server IP (leave blank if using local GPU)" "$(old INFERENCE_HOST)" false

# OS update policy
echo ""
info "OS updates: security and regular updates are installed daily by unattended-upgrades."
prompt AUTO_REBOOT "Reboot automatically when an update requires it? (at ${AUTO_REBOOT_TIME:-04:30}, only if no user is logged in) [Y/n]" "Y" false
case "${AUTO_REBOOT,,}" in
    n|no) AUTO_REBOOT="false" ;;
    *)    AUTO_REBOOT="true" ;;
esac
AUTO_REBOOT_TIME="${AUTO_REBOOT_TIME:-04:30}"

# Model the stack starts with (also used in litellm/config.yaml). monitor.sh
# warns until it is pulled.
OLLAMA_DEFAULT_MODEL="$(old OLLAMA_DEFAULT_MODEL mistral:7b-instruct-q4_K_M)"

# Auth API base URL
AUTH_API_BASE_URL="https://auth-api.${TRONEXUS_DOMAIN}"

# =============================================================================
# WRITE .env
# =============================================================================
header "Writing Configuration"

if [ -f "$ENV_FILE" ]; then
    cp -p "$ENV_FILE" "${ENV_FILE}.bak.${STAMP}"
    info "Previous .env saved as ${ENV_FILE}.bak.${STAMP}"
fi
cat > "$ENV_FILE" << ENV
# Generated by Tronexus installer on $(date)

# GENERAL
TRONEXUS_DOMAIN=${TRONEXUS_DOMAIN}
TZ=${TZ}

# POSTGRES
POSTGRES_USER=${POSTGRES_USER}
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
POSTGRES_DB=${POSTGRES_DB}

# AUTH API
AUTH_GOOGLE_CLIENT_ID=${AUTH_GOOGLE_CLIENT_ID}
AUTH_GOOGLE_CLIENT_SECRET=${AUTH_GOOGLE_CLIENT_SECRET}
AUTH_JWT_SECRET=${AUTH_JWT_SECRET}
AUTH_ACCESS_TOKEN_EXPIRE_MINUTES=15
AUTH_REFRESH_TOKEN_EXPIRE_DAYS=30
AUTH_API_BASE_URL=${AUTH_API_BASE_URL}
AUTH_DB_NAME=auth
AUTH_APP_ID=${AUTH_APP_ID}
AUTH_RATE_LIMIT_WINDOW=60
AUTH_RATE_LIMIT_MAX=20
AUTH_LOCKOUT_ATTEMPTS=10
AUTH_LOCKOUT_SECONDS=900

# REDIS
REDIS_HOST=tronexus-redis
REDIS_PORT=6379

# LITELLM
LITELLM_MASTER_KEY=${LITELLM_MASTER_KEY}

# OPEN WEBUI
WEBUI_SECRET_KEY=${WEBUI_SECRET_KEY}

# N8N
N8N_ENCRYPTION_KEY=${N8N_ENCRYPTION_KEY}
N8N_BASIC_AUTH_ACTIVE=false
N8N_BASIC_AUTH_USER=admin
N8N_BASIC_AUTH_PASSWORD=

# PGADMIN
PGADMIN_DEFAULT_EMAIL=${PGADMIN_DEFAULT_EMAIL}
PGADMIN_DEFAULT_PASSWORD=${PGADMIN_DEFAULT_PASSWORD}

# OLLAMA
OLLAMA_DEFAULT_MODEL=${OLLAMA_DEFAULT_MODEL}

# SSH (monitor.sh checks that sshd listens here and offers keys only)
SSH_PORT=${SSH_PORT}

# MONITORING
TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN}
TELEGRAM_CHAT_ID=${TELEGRAM_CHAT_ID}
INFERENCE_HOST=${INFERENCE_HOST}
HANDSHAKE_SCAN_THRESHOLD=$(old HANDSHAKE_SCAN_THRESHOLD 10000)
ERROR_SIGNATURE_THRESHOLD=$(old ERROR_SIGNATURE_THRESHOLD 5)
F2B_BAN_THRESHOLD=$(old F2B_BAN_THRESHOLD 30)
GPU_TEMP_THRESHOLD=$(old GPU_TEMP_THRESHOLD 85)
ENV

# Carry over anything the wizard does not manage (e.g. OPENAI_API_KEY).
if [ ${#OLD[@]} -gt 0 ]; then
    EXTRA=""
    for k in "${!OLD[@]}"; do
        grep -q "^${k}=" "$ENV_FILE" || EXTRA+="${k}=${OLD[$k]}"$'\n'
    done
    if [ -n "$EXTRA" ]; then
        printf '\n# Kept from the previous .env\n%s' "$EXTRA" >> "$ENV_FILE"
    fi
fi

chmod 600 "${TRONEXUS_DIR}/.env"
log ".env written and secured"

# =============================================================================
# OS UPDATE POLICY (unattended-upgrades override)
# =============================================================================
header "OS Update Policy"

# Site policy in its own file so package upgrades of unattended-upgrades never
# conflict with it. Security AND regular (-updates) origins, unused-dependency
# removal, and an optional reboot that only happens when a package requires it,
# at a quiet hour, and never while someone is logged in. Watchtower runs at
# 03:00, so container updates settle before any reboot.
cat > /etc/apt/apt.conf.d/52-tronexus << UU
// Tronexus site policy for unattended-upgrades (overrides 50unattended-upgrades)
// Generated by the Tronexus installer on $(date)
Unattended-Upgrade::Allowed-Origins:: "\${distro_id}:\${distro_codename}-updates";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "${AUTO_REBOOT}";
Unattended-Upgrade::Automatic-Reboot-WithUsers "false";
Unattended-Upgrade::Automatic-Reboot-Time "${AUTO_REBOOT_TIME}";
UU
if [ "$AUTO_REBOOT" = "true" ]; then
    log "Automatic reboot enabled (${AUTO_REBOOT_TIME}, only when required and no user logged in)"
else
    log "Automatic reboot disabled; reboot manually when /var/run/reboot-required appears"
fi

# =============================================================================
# CRON — MONITORING
# =============================================================================
if [ -n "$TELEGRAM_BOT_TOKEN" ]; then
    chmod +x "${TRONEXUS_DIR}/monitor/monitor.sh"
    mkdir -p "${TRONEXUS_DIR}/backups"
    CRON_LINE="0 18 * * * ${TRONEXUS_DIR}/monitor/monitor.sh >> ${TRONEXUS_DIR}/monitor/monitor.log 2>&1"
    (crontab -l 2>/dev/null | grep -v "monitor.sh"; echo "$CRON_LINE") | crontab -
    log "Monitoring cron job installed (daily at 18:00)"
fi

# =============================================================================
# START STACK
# =============================================================================
header "Starting Tronexus Stack"

cd "$TRONEXUS_DIR"
docker compose pull >> "$LOG_FILE" 2>&1
docker compose build >> "$LOG_FILE" 2>&1
docker compose up -d >> "$LOG_FILE" 2>&1

# Wait for stack to settle
info "Waiting for services to start..."
sleep 15

# Check container status
RUNNING=$(docker compose ps --status running --format "{{.Name}}" | wc -l)
TOTAL=$(docker compose ps --format "{{.Name}}" | wc -l)
log "${RUNNING}/${TOTAL} containers running"

# =============================================================================
# COMPLETION SUMMARY
# =============================================================================
header "Installation Complete"

echo -e "${GREEN}${BOLD}Tronexus stack v${TRONEXUS_VERSION} is running.${NC}\n"
echo -e "Your services are available at:\n"
echo -e "  ${CYAN}AI Interface:${NC}    https://${TRONEXUS_DOMAIN}"
echo -e "  ${CYAN}Auth API:${NC}        https://auth-api.${TRONEXUS_DOMAIN}/health"
echo -e "  ${CYAN}n8n Automation:${NC}  https://n8n.${TRONEXUS_DOMAIN}"
echo -e "  ${CYAN}pgAdmin:${NC}         https://pgadmin.${TRONEXUS_DOMAIN}"
echo ""
echo -e "${YELLOW}${BOLD}Next steps:${NC}"
echo -e "  1. Ensure DNS records point to this server for all subdomains"
echo -e "  2. Run the auth bootstrap: cd ${TRONEXUS_DIR} && bash scripts/bootstrap-auth.sh"
echo -e "  3. Pull your first AI model: docker exec tronexus-ollama ollama pull ${OLLAMA_DEFAULT_MODEL}"
echo ""
echo -e "${YELLOW}SSH:${NC} port ${SSH_PORT}, keys only (/etc/ssh/sshd_config.d/00-tronexus-hardening.conf)"
echo -e "${YELLOW}OS update policy:${NC} /etc/apt/apt.conf.d/52-tronexus (automatic reboot: ${AUTO_REBOOT})"
echo -e "${YELLOW}Credentials and secrets are stored in:${NC} ${TRONEXUS_DIR}/.env"
echo -e "${YELLOW}Installation log:${NC} ${LOG_FILE}"
echo ""
