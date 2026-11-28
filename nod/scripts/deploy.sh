#!/usr/bin/env bash
# deploy.sh — build and start the whole stack (nod + Traefik + OpenCode bridge).
#
#   sudo bash /opt/nod/scripts/deploy.sh              # build one service at a time, then start
#   sudo bash /opt/nod/scripts/deploy.sh --fast       # let Compose build everything in one pass
#   sudo bash /opt/nod/scripts/deploy.sh --up-only    # skip building (images already built)
#
# Images are built one service at a time and the builder cache is pruned after each build, so a
# 20 GB disk survives. Idempotent: re-running rebuilds changed images and recreates changed containers.
set -euo pipefail

STACK_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SELF_HOST="$STACK_DIR/nod/deployment/self-host"
OVERRIDE="$SELF_HOST/compose.override.yaml"
ENV_FILE="$SELF_HOST/.env"
MODE=${1:-slim}

[ -f "$ENV_FILE" ] || { echo "ERROR: $ENV_FILE missing — run scripts/bootstrap.sh first" >&2; exit 1; }

envval() { sed -n "s/^$1=//p" "$ENV_FILE" | tail -1; }
NOD_HOST=$(envval NOD_PUBLIC_URL); NOD_HOST=${NOD_HOST#*://}; NOD_HOST=${NOD_HOST%%/*}

# Compose resolves relative paths against the first compose file's directory: keep the override and the
# directories it builds next to nod's compose file (upstream tracked files stay untouched).
install -d "$SELF_HOST/bridge" "$SELF_HOST/traefik"
cp -a "$STACK_DIR/bridge/." "$SELF_HOST/bridge/"
sed "s/__NOD_HOST__/$NOD_HOST/g" "$STACK_DIR/traefik/dynamic.yml.tmpl" >"$SELF_HOST/traefik/dynamic.yml"
install -m 644 "$STACK_DIR/compose.override.yaml" "$OVERRIDE"
chmod 600 "$ENV_FILE"

COMPOSE=(docker compose
  -f "$SELF_HOST/compose.yaml"
  -f "$OVERRIDE"
  --env-file "$ENV_FILE")

echo "==> free disk before build"; df -h / | tail -1

case "$MODE" in
  --up-only)
    ;;
  --fast)
    "${COMPOSE[@]}" up -d --build --wait
    ;;
  *)
    # One image at a time, cache pruned after each: the browser and workspace images are ~2 GB each.
    for svc in opencode-bridge server workspace browser; do
      echo "==> building $svc"
      "${COMPOSE[@]}" build "$svc"
      docker builder prune -f >/dev/null || true
      df -h / | tail -1
    done
    ;;
esac

[ "$MODE" = --fast ] || {
  echo "==> starting the stack"
  "${COMPOSE[@]}" up -d --wait
}

docker image prune -f >/dev/null || true
echo "==> free disk after deploy"; df -h / | tail -1
echo
"${COMPOSE[@]}" ps
