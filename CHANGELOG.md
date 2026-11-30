# Changelog

All notable changes to the Tronexus stack. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [0.3] - 2026-11-30

Theme: security settings must be verified, not assumed. Lessons from running the stack
on a public home connection (a 45k-attempt SSH brute-force wave, Oct–Nov 2026).

### Fixed
- **SSH password login could stay on.** The installer edited `sshd_config`, but sshd keeps
  the first value it reads and includes `sshd_config.d/*.conf` at the top, so cloud-init's
  `50-cloud-init.conf` (`PasswordAuthentication yes`) won. Settings now live in
  `/etc/ssh/sshd_config.d/00-tronexus-hardening.conf`, are tested with `sshd -t`, and the
  result is checked with `sshd -T`.
- **fail2ban could be dead or blind without anyone noticing.** The installer now runs
  `fail2ban-client -t`, stops if the service is not active, matches the journal on
  Ubuntu's `ssh.service`, ignores localhost, and bans for one week.
- **Re-running the installer no longer replaces your secrets.** It used to regenerate
  every secret in `.env` (Postgres password, n8n encryption key, JWT secret), which cuts
  the stack off from its existing data. An existing `.env` now provides the defaults, its
  secrets are kept, keys the wizard does not manage are carried over, and the previous
  file is saved as `.env.bak.<timestamp>`. Secret defaults are never echoed.
- Wizard answers are assigned with `printf -v` instead of `eval`, and read from the
  terminal. The docs no longer suggest `curl … | sudo bash`, which fed the script to the
  wizard's prompts.
- "Next steps" pulls the model that `litellm/config.yaml` actually uses.

### Added
- **SSH port** wizard question (`SSH_PORT`, default: the current port), applied with the
  Ubuntu 24.04 `ssh.socket` procedure; UFW and fail2ban follow the chosen port.
- **Lockout guard:** the installer asks before disabling password login when the admin
  user has no authorised SSH key.
- `.env`: `SSH_PORT`, `OLLAMA_DEFAULT_MODEL`, `F2B_BAN_THRESHOLD`, `GPU_TEMP_THRESHOLD`.

### Changed
- **`monitor.sh` rewritten.** The report is `✅ Healthy` or `⚠️ Warning` with one line per
  problem; the LLM summary is gone (it used a hardcoded model and could invent or hide
  findings). New checks: fail2ban not running, silent sshd jail, SSH offering more than
  `publickey`, a listener on port 22, HTTPS endpoints, Ollama default model installed, GPU
  temperature, LiteLLM master key. A reboot by unattended-upgrades is a note, any other
  reboot a warning, and post-reboot log noise is skipped. No `sudo` (runs from root's cron).
- **Postgres is excluded from Watchtower** (`com.centurylinklabs.watchtower.enable=false`).
  Update it by hand, after a backup.

### Upgrade notes (v0.2 to v0.3)
1. Make sure your SSH key works: `ssh-copy-id <user>@<server>`, then log in with it.
2. `cd /opt/tronexus && git pull && docker compose up -d` (recreates Postgres with the label).
3. Re-run `sudo bash scripts/install.sh` from a console or a second open session. It writes
   the SSH drop-in, the new `jail.local` and the new `.env` keys. Check afterwards:
   `sudo sshd -T | grep -E '^(port|passwordauthentication)'` and `sudo fail2ban-client status sshd`.
4. Run `sudo /opt/tronexus/monitor/monitor.sh` once and fix anything it reports.

## [0.2] - 2026-09-11

Theme: the stack should be up at any time. An update must never become an outage.

### Changed
- **Container images are pinned to stable tags.** Rolling tags (`latest`, `main`,
  `main-latest`) could deliver breaking releases overnight. Every pulled image now uses a
  tag that still receives patch and minor updates but never crosses a major boundary:
  `caddy:2`, `litellm:main-stable`, `open-webui:0.11`, `n8n:2.38.6`, `pgadmin4:9`,
  `watchtower:1.7.1`. `ollama` deliberately stays on `latest` (stable API, new models need
  the newest release). Open WebUI and n8n have no rolling tag and are bumped by hand.
- **Watchtower now updates all pulled images.** It ran with `WATCHTOWER_LABEL_ENABLE=true`
  while no service carried the label, so it updated nothing. With pinned tags it is safe
  to cover everything; locally built images are still never touched.
- **Installer OS update policy.** `install.sh` no longer overwrites the packaged
  `/etc/apt/apt.conf.d/50unattended-upgrades` (and restores it if a v0.1 install replaced
  it). Site policy lives in `52-tronexus`: security *and* regular (`-updates`) origins,
  unused-dependency removal, and an optional automatic reboot at 04:30 that only fires when
  a package requires it and no user is logged in. The wizard asks for it (default: yes).

### Added
- `VERSION` file as the single source of the release number; the installer prints it and
  the website badge reads it at runtime.
- `monitor.sh`: dedicated SECURITY alert for unusual TLS handshake scan volume on port 443
  (`HANDSHAKE_SCAN_THRESHOLD` in `.env`); this noise is excluded from the generic error count.
- `AGENTS.md`: repository guide for AI tooling, including the image tag policy.
- Docs: *Updates & Reboots* section (three update layers, tag table, never-downgrade
  warning, upgrade notes from v0.1); *Dynamic IP / DDNS* guidance (one DDNS record, all
  hostnames as CNAMEs, Cloudflare 522 explained); *Mail spoofing* records (null MX, SPF,
  DMARC); FAQ entries for automatic reboots and the 522 symptom.

### Upgrade notes (v0.1 to v0.2)
1. Check the Open WebUI version you are running:
   `docker exec tronexus-openwebui sh -c 'grep -m1 version /app/package.json'`.
   If it is newer than 0.11, raise the tag in `docker-compose.yml` before pulling; an
   older image cannot start against a newer database.
2. `cd /opt/tronexus && git pull && docker compose pull && docker compose up -d`
3. Re-run `sudo bash scripts/install.sh` to restore the packaged unattended-upgrades file
   and write `52-tronexus`, or create that file by hand as documented.

## [0.1] - 2026-08

Initial alpha: Docker Compose stack (Caddy, Postgres, Redis, Ollama, LiteLLM, Open WebUI,
n8n, pgAdmin, Watchtower), custom Auth API, installer with Ubuntu hardening, Telegram
monitoring, website and docs.
