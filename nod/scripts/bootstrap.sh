#!/usr/bin/env bash
# bootstrap.sh — prepare an Ubuntu 22.04/24.04 host for the nod + Traefik + OpenCode bridge stack,
# fronted by Traefik behind the Cloudflare proxy.
#
#   sudo bash /opt/nod/scripts/bootstrap.sh
#
# Idempotent: safe to re-run. It upgrades packages, installs Docker Engine + Compose v2 from Docker's
# apt repo, enables unattended-upgrades, allows 80/443 only from Cloudflare's ranges (plus SSH and the
# lab shell port), blocks the cloud metadata service from containers, clones nod at the pinned tag and
# writes the stack's .env (generating every secret only when it is missing).
#
# Environment knobs:
#   NOD_SKIP_UPGRADE=1        skip apt upgrade/dist-upgrade
#   NOD_PUBLIC_URL=...        public origin (default https://nod.example.com)
set -euo pipefail

STACK_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
NOD_REPO=${NOD_REPO:-https://github.com/n8n-io/nod}
NOD_TAG=${NOD_TAG:-nod-v0.10.3}
NOD_DIR="$STACK_DIR/nod"
SELF_HOST="$NOD_DIR/deployment/self-host"
OVERRIDE="$SELF_HOST/compose.override.yaml"
PUBLIC_URL=${NOD_PUBLIC_URL:-https://nod.example.com}
MODEL=${NOD_LLM_MODEL:-opencode/deepseek-v4.1-flash-free}
BRIDGE_PORT=18387
NOD_HOST=${PUBLIC_URL#*://}
NOD_HOST=${NOD_HOST%%/*}

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run as root (sudo bash $0)"
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a

# --- 1. packages -------------------------------------------------------------
log "apt update and upgrade"
apt-get update -y
if [ "${NOD_SKIP_UPGRADE:-0}" != 1 ]; then
  apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade
  apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold dist-upgrade
fi
log "base packages"
apt-get -y install ca-certificates curl gnupg git openssl jq ufw unattended-upgrades iptables-persistent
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
curl -fsS https://www.cloudflare.com/ips-v4 -o /etc/nod/cloudflare-ips-v4
curl -fsS https://www.cloudflare.com/ips-v6 -o /etc/nod/cloudflare-ips-v6
grep -c . /etc/nod/cloudflare-ips-v4 | sed 's/^/ipv4 ranges: /'
grep -c . /etc/nod/cloudflare-ips-v6 | sed 's/^/ipv6 ranges: /'

# --- 5. firewall: ufw for the host, DOCKER-USER for published ports ---------
log "ufw: 22 + 31297, and 80/443 only from Cloudflare"
ufw --force reset >/dev/null
ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp comment 'ssh'
ufw allow 31297/tcp comment 'lab web shell - do not remove'
while read -r cidr; do
  [ -n "$cidr" ] || continue
  ufw allow from "$cidr" to any port 80 proto tcp comment 'cloudflare'
  ufw allow from "$cidr" to any port 443 proto tcp comment 'cloudflare'
done </etc/nod/cloudflare-ips-v4
while read -r cidr; do
  [ -n "$cidr" ] || continue
  ufw allow from "$cidr" to any port 80 proto tcp comment 'cloudflare'
  ufw allow from "$cidr" to any port 443 proto tcp comment 'cloudflare'
done </etc/nod/cloudflare-ips-v6
ufw --force enable

log "DOCKER-USER: Cloudflare-only edge + IMDS block"
cat >/usr/local/sbin/nod-firewall.sh <<'SH'
#!/bin/sh
# Idempotent. Two jobs:
#  1. containers must never reach the cloud metadata service (169.254.169.254)
#  2. published 80/443 must only be reachable from Cloudflare (Docker bypasses ufw)
set -eu
CF4=/etc/nod/cloudflare-ips-v4
IFACE=$(ip -o route show default | awk '{print $5; exit}')

iptables -n -L DOCKER-USER >/dev/null 2>&1 || iptables -N DOCKER-USER

# 1. IMDS
iptables -C DOCKER-USER -d 169.254.169.254/32 -j REJECT 2>/dev/null ||
  iptables -I DOCKER-USER 1 -d 169.254.169.254/32 -j REJECT

# 2. Cloudflare-only edge, keyed on the inbound interface so container egress is untouched
iptables -n -L NOD-EDGE >/dev/null 2>&1 || iptables -N NOD-EDGE
iptables -F NOD-EDGE
if [ -n "$IFACE" ]; then
  while read -r cidr; do
    [ -n "$cidr" ] || continue
    iptables -A NOD-EDGE -i "$IFACE" -s "$cidr" -p tcp -m multiport --dports 80,443 -j ACCEPT
  done <"$CF4"
  iptables -A NOD-EDGE -i "$IFACE" -p tcp -m multiport --dports 80,443 -j DROP
fi
iptables -C DOCKER-USER -j NOD-EDGE 2>/dev/null || iptables -I DOCKER-USER 1 -j NOD-EDGE
SH
chmod 0755 /usr/local/sbin/nod-firewall.sh
cat >/etc/systemd/system/nod-firewall.service <<'UNIT'
[Unit]
Description=Cloudflare-only edge firewall and cloud metadata block for Docker
After=docker.service network-online.target
Requires=docker.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/nod-firewall.sh

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now nod-firewall.service
netfilter-persistent save >/dev/null

# --- 6. nod source at the pinned tag ---------------------------------------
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

# --- 7. .env ----------------------------------------------------------------
log "nod .env"
( cd "$SELF_HOST" && sh setup.sh >/dev/null )
ENV_FILE="$SELF_HOST/.env"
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

# --- 8. validate -------------------------------------------------------------
log "compose validation"
cd "$STACK_DIR"
docker compose -f "$SELF_HOST/compose.yaml" -f "$OVERRIDE" --env-file "$ENV_FILE" config --quiet
log "bootstrap done. Next: bash $STACK_DIR/scripts/deploy.sh"
