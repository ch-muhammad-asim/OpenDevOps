#!/usr/bin/env bash
# bootstrap.sh — prepare an Ubuntu 22.04 host (24.04 expected to work, untested) for the
# nod + Traefik + OpenCode bridge stack behind the Cloudflare proxy.
#
#   sudo NOD_PUBLIC_URL=https://nod.example.com bash /opt/nod/scripts/bootstrap.sh
#
# Idempotent: safe to re-run (subsequent runs reuse NOD_PUBLIC_URL, LLM_MODEL,
# NOD_EXTRA_TCP_PORTS, and NOD_SSH_DISABLE_PASSWORD from the existing .env).
#
# Environment knobs:
#   NOD_SKIP_UPGRADE=1          skip apt upgrade/dist-upgrade
#   NOD_PUBLIC_URL=...          public origin (required on first run; reused from .env on re-run)
#   NOD_LLM_MODEL=...           default model ID (reused from .env on re-run)
#   NOD_EXTRA_TCP_PORTS=...     optional space/comma-separated extra TCP ports for ufw (default empty)
#   NOD_SSH_DISABLE_PASSWORD=1  opt-in: disable SSH password auth when root key auth is present (default 0)
set -euo pipefail

STACK_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
NOD_REPO=${NOD_REPO:-https://github.com/n8n-io/nod}
NOD_TAG=${NOD_TAG:-nod-v0.10.3}
NOD_DIR="$STACK_DIR/nod"
SELF_HOST="$NOD_DIR/deployment/self-host"
OVERRIDE="$SELF_HOST/compose.override.yaml"
ENV_FILE="$SELF_HOST/.env"
BRIDGE_PORT=18387

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
existing_env() {
  [ -f "$ENV_FILE" ] || return 0
  sed -n "s/^$1=//p" "$ENV_FILE" | tail -1
}

[ "$(id -u)" -eq 0 ] || die "run as root (sudo bash $0)"
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a

PUBLIC_URL=${NOD_PUBLIC_URL:-$(existing_env NOD_PUBLIC_URL)}
[ -n "$PUBLIC_URL" ] || die "set NOD_PUBLIC_URL (e.g. NOD_PUBLIC_URL=https://nod.example.com) on first run"
MODEL=${NOD_LLM_MODEL:-$(existing_env LLM_MODEL)}
MODEL=${MODEL:-opencode/deepseek-v4.1-flash-free}
if [ "${NOD_EXTRA_TCP_PORTS+set}" = set ]; then
  EXTRA_TCP_PORTS=$NOD_EXTRA_TCP_PORTS
else
  EXTRA_TCP_PORTS=$(existing_env NOD_EXTRA_TCP_PORTS)
fi
if [ "${NOD_SSH_DISABLE_PASSWORD+set}" = set ]; then
  SSH_DISABLE_PASSWORD=$NOD_SSH_DISABLE_PASSWORD
else
  SSH_DISABLE_PASSWORD=$(existing_env NOD_SSH_DISABLE_PASSWORD)
fi
SSH_DISABLE_PASSWORD=${SSH_DISABLE_PASSWORD:-0}

NOD_HOST=${PUBLIC_URL#*://}
NOD_HOST=${NOD_HOST%%/*}
[ -n "$NOD_HOST" ] || die "could not parse hostname from NOD_PUBLIC_URL=$PUBLIC_URL"

# Validate NOD_EXTRA_TCP_PORTS BEFORE touching ufw or any firewall rules.
for port in ${EXTRA_TCP_PORTS//,/ }; do
  [ -n "$port" ] || continue
  case "$port" in
    *[!0-9]*) die "invalid port in NOD_EXTRA_TCP_PORTS: $port" ;;
  esac
  if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
    die "port out of range in NOD_EXTRA_TCP_PORTS: $port"
  fi
done

validate_cf_files() {
  local f4=$1 f6=$2
  [ -s "$f4" ] && [ -s "$f6" ] || die "empty Cloudflare IP list"
  if grep -Evq '^[[:space:]]*$|^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$' "$f4"; then
    die "invalid IPv4 CIDR entry in Cloudflare list"
  fi
  if grep -Evq '^[[:space:]]*$|^[0-9a-fA-F:]+/[0-9]{1,3}$' "$f6"; then
    die "invalid IPv6 CIDR entry in Cloudflare list"
  fi
}

# --- 1. packages -------------------------------------------------------------
log "apt update and upgrade"
apt-get update -y
if [ "${NOD_SKIP_UPGRADE:-0}" != 1 ]; then
  apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade
  apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold dist-upgrade
fi
log "base packages"
apt-get -y install ca-certificates curl gnupg git openssl jq ufw unattended-upgrades
apt-get clean

# --- 2. Docker Engine + Compose v2 from Docker's official apt repo -----------
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
  log "Docker Engine + Compose v2"
  install -m 0755 -d /etc/apt/keyrings
  [ -s /etc/apt/keyrings/docker.asc ] ||
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  # shellcheck disable=SC1091
  . /etc/os-release
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu %s stable\n' \
    "$(dpkg --print-architecture)" "$VERSION_CODENAME" >/etc/apt/sources.list.d/docker.list
  apt-get update -y
  apt-get -y install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  apt-get clean
fi
log "Docker log rotation"
mkdir -p /etc/docker
if [ ! -s /etc/docker/daemon.json ]; then
  cat >/etc/docker/daemon.json <<'JSON'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
JSON
  systemctl restart docker
fi
systemctl enable --now docker
docker compose version

# --- 3. unattended security upgrades ----------------------------------------
log "unattended-upgrades"
cat >/etc/apt/apt.conf.d/20auto-upgrades <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
CONF
cat >/etc/apt/apt.conf.d/52unattended-upgrades-local <<'CONF'
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "false";
CONF
systemctl enable --now unattended-upgrades

# --- 4. Cloudflare ranges ----------------------------------------------------
log "Cloudflare IP ranges"
install -d -m 755 /etc/nod
tmp_v4=$(mktemp)
tmp_v6=$(mktemp)
trap 'rm -f "$tmp_v4" "$tmp_v6"' EXIT
curl -fsS --max-time 20 https://www.cloudflare.com/ips-v4 -o "$tmp_v4"
curl -fsS --max-time 20 https://www.cloudflare.com/ips-v6 -o "$tmp_v6"
validate_cf_files "$tmp_v4" "$tmp_v6"
install -m 644 "$tmp_v4" /etc/nod/cloudflare-ips-v4
install -m 644 "$tmp_v6" /etc/nod/cloudflare-ips-v6
rm -f "$tmp_v4" "$tmp_v6"
trap - EXIT
printf 'ipv4 ranges: %s\n' "$(grep -c '[^[:space:]]' /etc/nod/cloudflare-ips-v4)"
printf 'ipv6 ranges: %s\n' "$(grep -c '[^[:space:]]' /etc/nod/cloudflare-ips-v6)"
printf '%s\n' "$EXTRA_TCP_PORTS" >/etc/nod/extra-tcp-ports
chmod 644 /etc/nod/extra-tcp-ports

# --- 5. firewall: ufw (no reset, idempotent) + fail-closed DOCKER-USER -------
log "ufw: 22 (+ optional NOD_EXTRA_TCP_PORTS), and 80/443 only from Cloudflare"
sync_ufw_cloudflare() {
  local extra_ports=$1 cidr port num from
  # Allow SSH (and any extra ports) BEFORE setting default deny incoming.
  ufw allow 22/tcp comment 'ssh' >/dev/null
  for port in ${extra_ports//,/ }; do
    [ -n "$port" ] || continue
    ufw allow "${port}/tcp" comment 'nod-extra-port' >/dev/null
  done
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  # Add all desired Cloudflare rules first (idempotent; ufw skips duplicates).
  while read -r cidr || [ -n "$cidr" ]; do
    [ -n "$cidr" ] || continue
    ufw allow from "$cidr" to any port 80 proto tcp comment 'cloudflare' >/dev/null
    ufw allow from "$cidr" to any port 443 proto tcp comment 'cloudflare' >/dev/null
  done </etc/nod/cloudflare-ips-v4
  while read -r cidr || [ -n "$cidr" ]; do
    [ -n "$cidr" ] || continue
    ufw allow from "$cidr" to any port 80 proto tcp comment 'cloudflare' >/dev/null
    ufw allow from "$cidr" to any port 443 proto tcp comment 'cloudflare' >/dev/null
  done </etc/nod/cloudflare-ips-v6
  # Enable ufw BEFORE scanning `ufw status numbered` so pre-existing rules are visible on a first run.
  ufw --force enable >/dev/null
  # Remove any broad 80/443 ALLOW/LIMIT rules from Anywhere (IPv4, IPv6, port lists, port ranges
  # covering 80/443, `on <iface>`, blanket Anywhere, and standard Nginx/Apache/WWW web profiles)
  # that would bypass the Cloudflare-only policy.
  mapfile -t broad < <(
    ufw status numbered | awk '
      # BROAD_UFW_AWK_BEGIN
      {
        line = $0
        sub(/^\[[[:space:]]*/, "", line)
        num = line
        sub(/\].*$/, "", num)
        if (num !~ /^[0-9]+$/) next
        rest = line
        sub(/^[0-9]+\][[:space:]]+/, "", rest)
        work = rest
        sub(/[[:space:]]+#.*$/, "", work)
        gsub(/[[:space:]]*\(v6\)/, "", work)
        if (work !~ /[[:space:]](ALLOW|LIMIT)([[:space:]]+IN)?[[:space:]]+/) next
        if (work ~ /[[:space:]](ALLOW|LIMIT)[[:space:]]+OUT[[:space:]]+/) next
        lhs = work
        sub(/[[:space:]]+(ALLOW|LIMIT)([[:space:]]+IN)?[[:space:]]+.*$/, "", lhs)
        rhs = work
        sub(/^.*[[:space:]]+(ALLOW|LIMIT)([[:space:]]+IN)?[[:space:]]+/, "", rhs)
        sub(/[[:space:]]+$/, "", lhs)
        sub(/[[:space:]]+$/, "", rhs)
        if (rhs != "Anywhere") next
        has_iface = (lhs ~ /[[:space:]]+on[[:space:]]+[^[:space:]]+$/)
        sub(/[[:space:]]+on[[:space:]]+[^[:space:]]+$/, "", lhs)
        is_web_port = 0
        spec = lhs
        sub(/\/(tcp|udp)$/, "", spec)
        n = split(spec, toks, ",")
        for (i = 1; i <= n; i++) {
          t = toks[i]
          if (t == "80" || t == "443") {
            is_web_port = 1
          } else if (t ~ /^[0-9]+:[0-9]+$/) {
            split(t, r, ":")
            lo = r[1] + 0; hi = r[2] + 0
            if ((lo <= 80 && hi >= 80) || (lo <= 443 && hi >= 443)) is_web_port = 1
          }
        }
        is_blanket = (!has_iface && lhs == "Anywhere")
        is_web_app = (lhs == "Nginx Full" || lhs == "Nginx HTTP" || lhs == "Nginx HTTPS" || \
                      lhs == "Apache Full" || lhs == "Apache" || lhs == "Apache Secure" || \
                      lhs == "WWW Full" || lhs == "WWW" || lhs == "WWW Secure")
        if (is_web_port || is_blanket || is_web_app) {
          print num "|" rest
        }
      }
      # BROAD_UFW_AWK_END
    ' | sort -t'|' -k1,1rn
  )
  for entry in "${broad[@]}"; do
    [ -n "$entry" ] || continue
    num=${entry%%|*}
    desc=${entry#*|}
    ufw --force delete "$num" >/dev/null
    echo "Removed broad ufw rule #${num}: ${desc}"
  done
  # Delete only stale # cloudflare rules no longer in the current lists (reverse order).
  mapfile -t stale < <(
    ufw status numbered | awk '/# cloudflare/ {
      line = $0
      sub(/^\[[[:space:]]*/, "", line)
      num = line
      sub(/\].*$/, "", num)
      rest = line
      sub(/^[0-9]+\][[:space:]]+/, "", rest)
      n = split(rest, f, /[[:space:]]+/)
      if (num ~ /^[0-9]+$/ && n >= 4) print num, f[4]
    }' | sort -rn
  )
  for entry in "${stale[@]}"; do
    [ -n "$entry" ] || continue
    num=${entry%% *}
    from=${entry#* }
    if ! grep -Fxq "$from" /etc/nod/cloudflare-ips-v4 /etc/nod/cloudflare-ips-v6; then
      ufw --force delete "$num" >/dev/null
    fi
  done
}
sync_ufw_cloudflare "$EXTRA_TCP_PORTS"

log "DOCKER-USER: fail-closed Cloudflare-only edge + IMDS block"
cat >/usr/local/sbin/nod-firewall.sh <<'SH'
#!/bin/sh
# Idempotent, fail-closed. Two jobs:
#  1. containers must never reach the cloud metadata service (169.254.169.254)
#  2. published 80/443 must only be reachable from Cloudflare (Docker bypasses ufw)
set -eu
CF4=${1:-/etc/nod/cloudflare-ips-v4}

iptables -n -L DOCKER-USER >/dev/null 2>&1 || iptables -N DOCKER-USER

# 1. IMDS reject FIRST (installed even if the default route is not ready yet at boot)
iptables -C DOCKER-USER -d 169.254.169.254/32 -j REJECT 2>/dev/null ||
  iptables -I DOCKER-USER 1 -d 169.254.169.254/32 -j REJECT

# 2. Require default route/interface and a valid CIDR list before touching NOD-EDGE.
IFACE=$(ip -o route show default | awk '{print $5; exit}')
[ -n "$IFACE" ] || { echo "ERROR: no default route/interface found for NOD-EDGE" >&2; exit 1; }

[ -s "$CF4" ] || { echo "ERROR: $CF4 missing or empty" >&2; exit 1; }
if grep -Evq '^[[:space:]]*$|^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$' "$CF4"; then
  echo "ERROR: invalid CIDR line in $CF4" >&2
  exit 1
fi

# 3. Fail-closed Cloudflare-only edge: build staging chain (DROP first, ACCEPTs above it),
#    attach staging chain before touching NOD-EDGE, rebuild NOD-EDGE (DROP first), then drop staging.
iptables -n -L NOD-EDGE >/dev/null 2>&1 || iptables -N NOD-EDGE
iptables -n -L NOD-EDGE-STAGE >/dev/null 2>&1 || iptables -N NOD-EDGE-STAGE
iptables -F NOD-EDGE-STAGE
iptables -A NOD-EDGE-STAGE -i "$IFACE" -p tcp -m multiport --dports 80,443 -j DROP
while read -r cidr || [ -n "$cidr" ]; do
  [ -n "$cidr" ] || continue
  iptables -I NOD-EDGE-STAGE 1 -i "$IFACE" -s "$cidr" -p tcp -m multiport --dports 80,443 -j ACCEPT
done <"$CF4"
iptables -C DOCKER-USER -j NOD-EDGE-STAGE 2>/dev/null || iptables -I DOCKER-USER 1 -j NOD-EDGE-STAGE

iptables -F NOD-EDGE
iptables -A NOD-EDGE -i "$IFACE" -p tcp -m multiport --dports 80,443 -j DROP
while read -r cidr || [ -n "$cidr" ]; do
  [ -n "$cidr" ] || continue
  iptables -I NOD-EDGE 1 -i "$IFACE" -s "$cidr" -p tcp -m multiport --dports 80,443 -j ACCEPT
done <"$CF4"
iptables -C DOCKER-USER -j NOD-EDGE 2>/dev/null || iptables -I DOCKER-USER 1 -j NOD-EDGE

while iptables -C DOCKER-USER -j NOD-EDGE-STAGE 2>/dev/null; do
  iptables -D DOCKER-USER -j NOD-EDGE-STAGE
done
iptables -F NOD-EDGE-STAGE
iptables -X NOD-EDGE-STAGE
SH
chmod 0755 /usr/local/sbin/nod-firewall.sh
cat >/etc/systemd/system/nod-firewall.service <<'UNIT'
[Unit]
Description=Cloudflare-only edge firewall and cloud metadata block for Docker
After=network-online.target
Wants=network-online.target
Before=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
Restart=on-failure
RestartSec=5
ExecStart=/usr/local/sbin/nod-firewall.sh

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable nod-firewall.service
systemctl restart nod-firewall.service

# --- 6. weekly Cloudflare IP refresh timer (fail-closed, no ufw reset) -------
log "weekly Cloudflare IP refresh timer"
cat >/usr/local/sbin/nod-refresh-cf-ips.sh <<'SH'
#!/usr/bin/env bash
# Re-fetch Cloudflare IP ranges and refresh NOD-EDGE + ufw only when lists are valid and changed.
set -euo pipefail
tmp4=$(mktemp)
tmp6=$(mktemp)
trap 'rm -f "$tmp4" "$tmp6"' EXIT

curl -fsS --max-time 20 https://www.cloudflare.com/ips-v4 -o "$tmp4"
curl -fsS --max-time 20 https://www.cloudflare.com/ips-v6 -o "$tmp6"

[ -s "$tmp4" ] && [ -s "$tmp6" ] || { echo "ERROR: empty Cloudflare IP list" >&2; exit 1; }
if grep -Evq '^[[:space:]]*$|^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$' "$tmp4"; then
  echo "ERROR: invalid IPv4 CIDR entry" >&2
  exit 1
fi
if grep -Evq '^[[:space:]]*$|^[0-9a-fA-F:]+/[0-9]{1,3}$' "$tmp6"; then
  echo "ERROR: invalid IPv6 CIDR entry" >&2
  exit 1
fi

# Skip all firewall work when neither list changed.
if [ -f /etc/nod/cloudflare-ips-v4 ] && [ -f /etc/nod/cloudflare-ips-v6 ] &&
   cmp -s "$tmp4" /etc/nod/cloudflare-ips-v4 && cmp -s "$tmp6" /etc/nod/cloudflare-ips-v6; then
  exit 0
fi

# Apply the new lists FIRST; only install them as current after both firewall & ufw updates succeed.
/usr/local/sbin/nod-firewall.sh "$tmp4"

# Update ONLY Cloudflare rules in ufw without resetting or disabling ufw.
while read -r cidr || [ -n "$cidr" ]; do
  [ -n "$cidr" ] || continue
  ufw allow from "$cidr" to any port 80 proto tcp comment 'cloudflare' >/dev/null
  ufw allow from "$cidr" to any port 443 proto tcp comment 'cloudflare' >/dev/null
done <"$tmp4"
while read -r cidr || [ -n "$cidr" ]; do
  [ -n "$cidr" ] || continue
  ufw allow from "$cidr" to any port 80 proto tcp comment 'cloudflare' >/dev/null
  ufw allow from "$cidr" to any port 443 proto tcp comment 'cloudflare' >/dev/null
done <"$tmp6"

mapfile -t stale < <(
  ufw status numbered | awk '/# cloudflare/ {
    line = $0
    sub(/^\[[[:space:]]*/, "", line)
    num = line
    sub(/\].*$/, "", num)
    rest = line
    sub(/^[0-9]+\][[:space:]]+/, "", rest)
    n = split(rest, f, /[[:space:]]+/)
    if (num ~ /^[0-9]+$/ && n >= 4) print num, f[4]
  }' | sort -rn
)
for entry in "${stale[@]}"; do
  [ -n "$entry" ] || continue
  num=${entry%% *}
  from=${entry#* }
  if ! grep -Fxq "$from" "$tmp4" "$tmp6"; then
    ufw --force delete "$num" >/dev/null
  fi
done

install -d -m 755 /etc/nod
install -m 644 "$tmp4" /etc/nod/cloudflare-ips-v4
install -m 644 "$tmp6" /etc/nod/cloudflare-ips-v6
SH
chmod 0755 /usr/local/sbin/nod-refresh-cf-ips.sh
cat >/etc/systemd/system/nod-cf-refresh.service <<'UNIT'
[Unit]
Description=Refresh Cloudflare IP ranges for nod firewall
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nod-refresh-cf-ips.sh
UNIT
cat >/etc/systemd/system/nod-cf-refresh.timer <<'UNIT'
[Unit]
Description=Weekly refresh of Cloudflare IP ranges for nod firewall

[Timer]
OnCalendar=weekly
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now nod-cf-refresh.timer

# --- 7. opt-in SSH password-auth hardening -----------------------------------
log "SSH password authentication hardening (opt-in NOD_SSH_DISABLE_PASSWORD=1)"
if [ "$SSH_DISABLE_PASSWORD" = "1" ]; then
  if [ -s /root/.ssh/authorized_keys ]; then
    [ -f /etc/ssh/sshd_config.bak.nod ] || cp -a /etc/ssh/sshd_config /etc/ssh/sshd_config.bak.nod
    install -d -m 755 /etc/ssh/sshd_config.d
    cat >/etc/ssh/sshd_config.d/10-nod-hardening.conf <<'CONF'
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
CONF
    chmod 644 /etc/ssh/sshd_config.d/10-nod-hardening.conf
    if sshd -t; then
      systemctl reload ssh 2>/dev/null || systemctl reload sshd
      echo "SSH password auth disabled (NOD_SSH_DISABLE_PASSWORD=1 and root key auth confirmed)."
    else
      rm -f /etc/ssh/sshd_config.d/10-nod-hardening.conf
      die "sshd -t failed after SSH hardening; rolled back"
    fi
  else
    echo "SKIP: NOD_SSH_DISABLE_PASSWORD=1 set, but /root/.ssh/authorized_keys is empty; leaving sshd untouched."
  fi
else
  echo "SKIP: NOD_SSH_DISABLE_PASSWORD!=1 (opt-in); leaving sshd password auth untouched."
fi

# --- 8. nod source at the pinned tag -----------------------------------------
log "nod $NOD_TAG -> $NOD_DIR"
if [ ! -d "$NOD_DIR/.git" ]; then
  git clone --branch "$NOD_TAG" --depth 1 "$NOD_REPO" "$NOD_DIR"
else
  git -C "$NOD_DIR" fetch --tags --depth 1 origin "refs/tags/$NOD_TAG:refs/tags/$NOD_TAG" || true
  git -C "$NOD_DIR" checkout -f "$NOD_TAG"
fi
[ -f "$SELF_HOST/compose.yaml" ] || die "nod compose file missing at $SELF_HOST"

# Compose resolves relative paths against the FIRST compose file's directory, so the override and the
# directories it builds (bridge/, traefik/) are placed next to nod's compose file. nod's own
# tracked files are never modified: these are new, untracked paths.
log "stack assets -> $SELF_HOST"
install -d "$SELF_HOST/bridge" "$SELF_HOST/traefik"
cp -a "$STACK_DIR/bridge/." "$SELF_HOST/bridge/"
install -m 644 "$STACK_DIR/traefik/dynamic.yml.tmpl" "$SELF_HOST/traefik/dynamic.yml.tmpl"
sed "s/__NOD_HOST__/$NOD_HOST/g" "$STACK_DIR/traefik/dynamic.yml.tmpl" >"$SELF_HOST/traefik/dynamic.yml"
chmod 644 "$SELF_HOST/traefik/dynamic.yml"
install -m 644 "$STACK_DIR/compose.override.yaml" "$OVERRIDE"

# --- 9. .env -----------------------------------------------------------------
log "nod .env"
( cd "$SELF_HOST" && sh setup.sh >/dev/null )
chmod 600 "$ENV_FILE"

set_env() { # set_env KEY VALUE — replace or append, never print the value
  local key=$1 value=$2 tmp
  tmp=$(mktemp)
  awk -v k="$key" -v v="$value" '
    $0 ~ "^"k"=" { print k"="v; found=1; next }
    { print }
    END { if (!found) print k"="v }
  ' "$ENV_FILE" >"$tmp"
  cat "$tmp" >"$ENV_FILE"
  rm -f "$tmp"
}
get_env() { sed -n "s/^$1=//p" "$ENV_FILE" | tail -1; }
secret_or_new() { # secret_or_new KEY GENERATOR...
  local current
  current=$(get_env "$1")
  if [ -n "$current" ]; then printf '%s' "$current"; else shift; "$@"; fi
}

BRIDGE_KEY=$(secret_or_new OPENCODE_BRIDGE_API_KEY openssl rand -hex 32)

set_env COMPOSE_PROJECT_NAME nod-server
set_env NOD_IMAGE_TAG local
set_env NOD_BIND_ADDRESS 127.0.0.1
set_env NOD_PUBLIC_URL "$PUBLIC_URL"
set_env NOD_EXTRA_TCP_PORTS "$EXTRA_TCP_PORTS"
set_env NOD_SSH_DISABLE_PASSWORD "$SSH_DISABLE_PASSWORD"
set_env NOD_ANALYTICS_ENABLED false
set_env NOD_FEEDBACK_ENABLED false
set_env NOD_ONBOARDING_EMAIL_URL ""
set_env LLM_PROVIDER compatible
set_env LLM_MODEL "$MODEL"
set_env OPENAI_COMPATIBLE_BASE_URL "http://opencode-bridge:${BRIDGE_PORT}/v1"
set_env OPENAI_COMPATIBLE_API_KEY "$BRIDGE_KEY"
set_env OPENCODE_BRIDGE_API_KEY "$BRIDGE_KEY"
set_env NOD_BRIDGE_MEMORY 1g
chmod 600 "$ENV_FILE"

# --- 10. daily backups timer (upstream backup.sh, keep 7) --------------------
log "daily nod backup timer (/var/backups/nod, keep 7)"
install -d -m 700 /var/backups/nod
cat >/usr/local/sbin/nod-backup.sh <<SH
#!/usr/bin/env bash
# Daily backup via nod's upstream backup.sh (includes .env / NOD_VAULT_KEY, postgres, volumes).
# Note: upstream backup.sh briefly stops server, browser, and workspace while snapshotting.
set -euo pipefail
umask 077
BACKUP_ROOT=/var/backups/nod
SELF_HOST="$SELF_HOST"
install -d -m 700 "\$BACKUP_ROOT"
stamp=\$(date -u +%Y%m%dT%H%M%SZ)
sh "\$SELF_HOST/backup.sh" "\$BACKUP_ROOT/\$stamp"
chmod 700 "\$BACKUP_ROOT/\$stamp"
# Keep the 7 newest timestamped backups.
mapfile -t dirs < <(find "\$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d | sort)
count=\${#dirs[@]}
if [ "\$count" -gt 7 ]; then
  for ((i = 0; i < count - 7; i++)); do
    rm -rf "\${dirs[i]}"
  done
fi
SH
chmod 0755 /usr/local/sbin/nod-backup.sh
cat >/etc/systemd/system/nod-backup.service <<'UNIT'
[Unit]
Description=Daily backup of nod database, volumes, and .env (NOD_VAULT_KEY)
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nod-backup.sh
UNIT
cat >/etc/systemd/system/nod-backup.timer <<'UNIT'
[Unit]
Description=Daily nod backup schedule

[Timer]
OnCalendar=*-*-* 03:00:00 UTC
Persistent=true

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now nod-backup.timer

# --- 11. validate ------------------------------------------------------------
log "compose validation"
cd "$STACK_DIR"
docker compose -f "$SELF_HOST/compose.yaml" -f "$OVERRIDE" --env-file "$ENV_FILE" config --quiet
log "bootstrap done. Next: bash $STACK_DIR/scripts/deploy.sh"
