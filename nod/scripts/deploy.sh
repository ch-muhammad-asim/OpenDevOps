#!/usr/bin/env bash
# deploy.sh — build and start the whole stack (nod + Traefik + OpenCode bridge).
#
#   sudo bash /opt/nod/scripts/deploy.sh              # prune + build one service at a time, then start
#   sudo bash /opt/nod/scripts/deploy.sh --fast       # prune + let Compose build everything in one pass
#   sudo bash /opt/nod/scripts/deploy.sh --up-only    # skip building (images already built)
#
# Images are built one service at a time and the builder cache is pruned before and after each build.
# Builds abort early when free space on / is below 8 GB.
set -euo pipefail

STACK_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SELF_HOST="$STACK_DIR/nod/deployment/self-host"
OVERRIDE="$SELF_HOST/compose.override.yaml"
ENV_FILE="$SELF_HOST/.env"
MODE=${1:-slim}
MIN_FREE_KB=$((8 * 1024 * 1024)) # 8 GB minimum free disk before building

[ -f "$ENV_FILE" ] || { echo "ERROR: $ENV_FILE missing — run scripts/bootstrap.sh first" >&2; exit 1; }

envval() { sed -n "s/^$1=//p" "$ENV_FILE" | tail -1; }
NOD_HOST=$(envval NOD_PUBLIC_URL); NOD_HOST=${NOD_HOST#*://}; NOD_HOST=${NOD_HOST%%/*}
[ -n "$NOD_HOST" ] || { echo "ERROR: NOD_PUBLIC_URL missing in $ENV_FILE" >&2; exit 1; }

# Compose resolves relative paths against the first compose file's directory: keep the override and the
# directories it builds next to nod's compose file (upstream tracked files stay untouched).
install -d "$SELF_HOST/bridge" "$SELF_HOST/traefik"
cp -a "$STACK_DIR/bridge/." "$SELF_HOST/bridge/"
install -m 644 "$STACK_DIR/traefik/dynamic.yml.tmpl" "$SELF_HOST/traefik/dynamic.yml.tmpl"
sed "s/__NOD_HOST__/$NOD_HOST/g" "$SELF_HOST/traefik/dynamic.yml.tmpl" >"$SELF_HOST/traefik/dynamic.yml"
chmod 644 "$SELF_HOST/traefik/dynamic.yml"
install -m 644 "$STACK_DIR/compose.override.yaml" "$OVERRIDE"
chmod 600 "$ENV_FILE"

COMPOSE=(docker compose
  -f "$SELF_HOST/compose.yaml"
  -f "$OVERRIDE"
  --env-file "$ENV_FILE")

echo "==> free disk before deploy"; df -h / | tail -1

if [ "$MODE" != --up-only ]; then
  docker image prune -f >/dev/null || true
  docker builder prune -f >/dev/null || true
  avail_kb=$(df -Pk / | awk 'NR==2 {print $4}')
  if [ "$avail_kb" -lt "$MIN_FREE_KB" ]; then
    echo "ERROR: only $((avail_kb / 1024)) MB free on / (need >= 8192 MB before building; use --up-only or grow disk)" >&2
    exit 1
  fi
fi

case "$MODE" in
  --up-only)
    ;;
  --fast)
    "${COMPOSE[@]}" up -d --build --wait
    ;;
  *)
    # One image at a time, cache pruned before and after each: browser and workspace are ~2-3 GB each.
    for svc in opencode-bridge server workspace browser; do
      echo "==> building $svc"
      docker image prune -f >/dev/null || true
      docker builder prune -f >/dev/null || true
      "${COMPOSE[@]}" build "$svc"
      docker builder prune -f >/dev/null || true
      df -h / | tail -1
    done
    ;;
esac

[ "$MODE" = --fast ] || {
  echo "==> starting the stack"
  "${COMPOSE[@]}" up -d --remove-orphans --wait
}

docker image prune -f >/dev/null || true
echo "==> free disk after deploy"; df -h / | tail -1
echo
"${COMPOSE[@]}" ps
