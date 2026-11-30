#!/bin/bash
# =============================================================================
# TRONEXUS STACK — Server Monitor
# =============================================================================
# Runs daily from root's crontab (installed by scripts/install.sh):
#   0 18 * * * /opt/tronexus/monitor/monitor.sh >> /opt/tronexus/monitor/monitor.log 2>&1
#
# Report: "✅ Healthy", or "⚠️ Warning" with one short line per problem.
# "ℹ️" lines are notes that need no action (e.g. a planned reboot). No LLM
# summary and no statistics: the message should be readable in five seconds.
# The same text goes to Telegram (if configured) and to stdout / monitor.log.
# Thresholds come from .env; see .env.example.
# =============================================================================

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
TRONEXUS_DIR="/opt/tronexus"

set -a
# shellcheck source=/dev/null
source "${TRONEXUS_DIR}/.env"
set +a

ERROR_SIGNATURE_THRESHOLD="${ERROR_SIGNATURE_THRESHOLD:-5}"
HANDSHAKE_SCAN_THRESHOLD="${HANDSHAKE_SCAN_THRESHOLD:-10000}"
F2B_BAN_THRESHOLD="${F2B_BAN_THRESHOLD:-30}"
GPU_TEMP_THRESHOLD="${GPU_TEMP_THRESHOLD:-85}"
SSH_PORT="${SSH_PORT:-22}"

DATE=$(date '+%d %b %Y %H:%M')
NOW=$(date +%s)
SINCE_24H=$((NOW - 86400))
CUTOFF_24H=$(date -d "@${SINCE_24H}" '+%Y-%m-%d %H:%M:%S')
WARNINGS=()
NOTES=()

warn() { WARNINGS+=("$1"); }
note() { NOTES+=("$1"); }

# ── Reboot in the last 24h ───────────────────────────────────────────────────
# A reboot by unattended-upgrades (Automatic-Reboot, see 52-tronexus) is a
# note; any other reboot is a warning. After a reboot, container logs are only
# read from 10 minutes after boot so shutdown/startup noise is not reported.
UPTIME_S=$(awk '{print int($1)}' /proc/uptime)
BOOT=$((NOW - UPTIME_S))
LOG_SINCE=$SINCE_24H
if [ "$UPTIME_S" -lt 86400 ]; then
    BOOT_HUMAN=$(date -d "@${BOOT}" '+%d %b %H:%M')
    UU_LOG=/var/log/unattended-upgrades/unattended-upgrades.log
    # unattended-upgrades schedules the reboot before it happens; look for that
    # line in the 26h before boot.
    UU_CUTOFF=$(date -d "@$((BOOT - 93600))" '+%Y-%m-%d %H:%M:%S')
    if [ -r "$UU_LOG" ] && awk -v c="$UU_CUTOFF" '($1" "$2) >= c' "$UU_LOG" | grep -q "Reboot scheduled for"; then
        note "Rebooted at ${BOOT_HUMAN} by unattended-upgrades"
    else
        warn "Unplanned reboot at ${BOOT_HUMAN} (not by unattended-upgrades)"
    fi
    if [ $((BOOT + 600)) -gt "$LOG_SINCE" ]; then
        LOG_SINCE=$((BOOT + 600))
    fi
fi

# ── Containers: health and restart loops ─────────────────────────────────────
for container in $(docker ps --filter "health=unhealthy" --format "{{.Names}}" 2>/dev/null); do
    docker restart "$container" > /dev/null 2>&1
    warn "${container} was unhealthy (restarted)"
done
for container in $(docker ps --filter "status=restarting" --format "{{.Names}}" 2>/dev/null); do
    warn "${container} is in a restart loop"
done

# ── Container logs: recurring errors ─────────────────────────────────────────
# Count DISTINCT error signatures, not raw lines: one multi-line stack trace
# would otherwise be counted many times. Timestamps, numbers and hex are
# normalised out so repeats of the same error collapse into one signature.
if [ "$LOG_SINCE" -lt "$NOW" ]; then
    for container in $(docker ps --format "{{.Names}}"); do
        TOP=$(docker logs --since "$LOG_SINCE" "$container" 2>&1 \
            | grep -iE "error|fatal|critical" \
            | grep -viE "deprecat|warn|info|health|handshake error|no certificate available" \
            | sed -E 's/^[0-9]{4}-[0-9-]*T[0-9:.]+Z?[[:space:]]*//; s/0x[0-9a-fA-F]+/0xHEX/g; s/[0-9]+/N/g; s/[[:space:]]+/ /g; s/^ //; s/ $//' \
            | sort | uniq -c | sort -rn | head -1)
        COUNT=$(echo "$TOP" | awk '{print $1}'); COUNT=${COUNT:-0}
        if [ "$COUNT" -gt "$ERROR_SIGNATURE_THRESHOLD" ]; then
            SIG=$(echo "$TOP" | sed -E 's/^[[:space:]]*[0-9]+[[:space:]]*//' | cut -c1-100)
            warn "${container}: ${COUNT}x \"${SIG}\""
        fi
    done
fi

# ── TLS handshake scan volume ────────────────────────────────────────────────
# Public 443 gets constant background scanning that Caddy logs as "handshake
# error". Only an unusual spike is reported. Calibrate HANDSHAKE_SCAN_THRESHOLD
# to ~2x the normal daily count:
#   docker logs --since 24h tronexus-caddy 2>&1 | grep -c "handshake error"
HANDSHAKE_SCANS=$(docker logs --since 24h tronexus-caddy 2>&1 | grep -ic "handshake error")
if [ "$HANDSHAKE_SCANS" -gt "$HANDSHAKE_SCAN_THRESHOLD" ]; then
    warn "TLS scan spike: ${HANDSHAKE_SCANS} handshake probes in 24h (threshold ${HANDSHAKE_SCAN_THRESHOLD})"
fi

# ── Disk ─────────────────────────────────────────────────────────────────────
DISK_USAGE=$(df / | awk 'NR==2 {print $5}' | tr -d '%')
if [ "$DISK_USAGE" -gt 80 ]; then
    warn "Disk ${DISK_USAGE}% full"
fi

# ── fail2ban ─────────────────────────────────────────────────────────────────
# A broken jail file stops fail2ban from starting without any other symptom,
# and a jail with the wrong journal match runs but never sees a failed login.
# Both leave SSH unprotected, so both are warnings.
f2b_since() {  # lines from fail2ban.log(.1) in the last 24h
    cat /var/log/fail2ban.log.1 /var/log/fail2ban.log 2>/dev/null \
        | awk -v c="$CUTOFF_24H" '($1" "$2) >= c'
}
if ! systemctl is-active --quiet fail2ban; then
    warn "fail2ban is not running: SSH has no brute-force protection"
else
    BANS=$(f2b_since | grep -c "\] Ban ")
    if [ "$BANS" -gt "$F2B_BAN_THRESHOLD" ]; then
        warn "fail2ban: ${BANS} bans in 24h (threshold ${F2B_BAN_THRESHOLD})"
    fi
    SSH_FAILS=$(journalctl _SYSTEMD_UNIT=ssh.service --since "@${SINCE_24H}" --no-pager -q 2>/dev/null \
        | grep -cE "Failed password|Invalid user|authentication failure|Connection closed by invalid user")
    F2B_SEEN=$(f2b_since | grep -c "\[sshd\] Found")
    if [ "$SSH_FAILS" -gt 0 ] && [ "$F2B_SEEN" -eq 0 ]; then
        warn "fail2ban sshd jail is silent: ${SSH_FAILS} failed SSH logins in 24h, none detected"
    fi
fi

# ── SSH exposure ─────────────────────────────────────────────────────────────
# Ask the running sshd which auth methods it offers (auth method "none" makes
# it list them). Anything besides publickey means password login is back on,
# e.g. through a drop-in in /etc/ssh/sshd_config.d/. Localhost is in
# fail2ban's ignoreip, so this probe never bans the host.
SSH_METHODS=$(ssh -p "$SSH_PORT" -o BatchMode=yes -o ConnectTimeout=5 \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    -o PreferredAuthentications=none nobody@127.0.0.1 true 2>&1 \
    | sed -nE 's/.*Permission denied \(([^)]*)\).*/\1/p')
if [ -z "$SSH_METHODS" ]; then
    warn "sshd does not answer on port ${SSH_PORT}"
elif [ "$SSH_METHODS" != "publickey" ]; then
    warn "SSH offers '${SSH_METHODS}' on port ${SSH_PORT} (expected publickey only)"
fi
if [ "$SSH_PORT" != "22" ] && [ -n "$(ss -Htln 'sport = :22' 2>/dev/null)" ]; then
    warn "Something listens on port 22 (SSH should be on ${SSH_PORT} only)"
fi

# ── HTTPS endpoints ──────────────────────────────────────────────────────────
# Resolved to 127.0.0.1 so the check exercises Caddy, its certificate and the
# backend without depending on router hairpin NAT.
for host_path in "${TRONEXUS_DOMAIN}/" "auth-api.${TRONEXUS_DOMAIN}/health" \
                 "n8n.${TRONEXUS_DOMAIN}/" "pgadmin.${TRONEXUS_DOMAIN}/"; do
    host="${host_path%%/*}"
    CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
        --resolve "${host}:443:127.0.0.1" "https://${host_path}")
    if [ "$CODE" = "000" ]; then
        warn "https://${host_path} unreachable (TLS or Caddy problem)"
    elif [ "$CODE" -ge 500 ]; then
        warn "https://${host_path} returns ${CODE}"
    fi
done

# ── Backup ───────────────────────────────────────────────────────────────────
if [ -f "${TRONEXUS_DIR}/backups/backup.log" ]; then
    if ! tail -1 "${TRONEXUS_DIR}/backups/backup.log" | grep -q "completed"; then
        warn "Last backup did not complete"
    fi
fi

# ── Auth API key expiry ──────────────────────────────────────────────────────
EXPIRING_KEYS=$(docker exec tronexus-postgres psql -U "$POSTGRES_USER" -d auth -t -c "
    SELECT ak.name || ' (app: ' || a.name || ', expires: ' || TO_CHAR(ak.expires_at, 'DD Mon YYYY') || ')'
    FROM api_keys ak
    JOIN apps a ON a.id = ak.app_id
    WHERE ak.revoked = false
      AND ak.expires_at BETWEEN now() AND now() + INTERVAL '14 days';
" 2>/dev/null | sed '/^\s*$/d; s/^ *//')
while IFS= read -r key_line; do
    [ -n "$key_line" ] && warn "API key expiring: ${key_line}"
done <<< "$EXPIRING_KEYS"

# ── apt security updates ─────────────────────────────────────────────────────
SECURITY_UPDATES=$(apt list --upgradable 2>/dev/null | grep -ic security)
if [ "$SECURITY_UPDATES" -gt 0 ]; then
    warn "${SECURITY_UPDATES} security updates pending (unattended-upgrades should have installed them)"
fi

# ── Inference: Ollama up, default model installed, GPU temperature ───────────
if [ -n "$INFERENCE_HOST" ]; then
    MODELS=$(curl -s --connect-timeout 5 "http://${INFERENCE_HOST}:11434/api/tags" \
        | python3 -c 'import json,sys; print("\n".join(m["name"] for m in json.load(sys.stdin)["models"]))' 2>/dev/null) \
        || MODELS="__down__"
    OLLAMA_WHERE="remote Ollama at ${INFERENCE_HOST}"
else
    if RAW=$(docker exec tronexus-ollama ollama list 2>/dev/null); then
        MODELS=$(awk 'NR>1 {print $1}' <<< "$RAW")
    else
        MODELS="__down__"
    fi
    OLLAMA_WHERE="tronexus-ollama"
fi
if [ "$MODELS" = "__down__" ]; then
    warn "${OLLAMA_WHERE} unreachable"
elif [ -n "$OLLAMA_DEFAULT_MODEL" ]; then
    WANT="$OLLAMA_DEFAULT_MODEL"
    [[ "$WANT" == *:* ]] || WANT="${WANT}:latest"
    if ! grep -qxF "$WANT" <<< "$MODELS"; then
        warn "Model ${WANT} not installed on ${OLLAMA_WHERE} (ollama pull ${WANT})"
    fi
fi
if [ -z "$INFERENCE_HOST" ] && command -v nvidia-smi > /dev/null; then
    GPU_TEMP=$(nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits 2>/dev/null | sort -rn | head -1)
    if [ -n "$GPU_TEMP" ] && [ "$GPU_TEMP" -gt "$GPU_TEMP_THRESHOLD" ]; then
        warn "GPU at ${GPU_TEMP}°C (threshold ${GPU_TEMP_THRESHOLD}°C)"
    fi
fi

# ── LiteLLM master key ───────────────────────────────────────────────────────
# Newer LiteLLM releases refuse to start without a master key
# (UnsafeMasterKeyError), which a Watchtower update can bring in overnight.
if [ -z "$LITELLM_MASTER_KEY" ]; then
    warn "LITELLM_MASTER_KEY missing from .env (generate: openssl rand -hex 16)"
fi
if docker logs --since 24h tronexus-litellm 2>&1 | grep -q "UnsafeMasterKeyError"; then
    warn "LiteLLM: UnsafeMasterKeyError in the last 24h (check LITELLM_MASTER_KEY)"
fi

# ── Report ───────────────────────────────────────────────────────────────────
if [ ${#WARNINGS[@]} -eq 0 ]; then
    REPORT="✅ Healthy — Tronexus ${DATE}"
else
    REPORT="⚠️ Warning — Tronexus ${DATE}"
    for w in "${WARNINGS[@]}"; do REPORT+=$'\n'"• ${w}"; done
fi
for n in "${NOTES[@]}"; do REPORT+=$'\n'"ℹ️ ${n}"; done

echo "$REPORT"
if [ -n "$TELEGRAM_BOT_TOKEN" ] && [ -n "$TELEGRAM_CHAT_ID" ]; then
    curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
        -d chat_id="$TELEGRAM_CHAT_ID" \
        --data-urlencode "text=${REPORT}" > /dev/null
fi
