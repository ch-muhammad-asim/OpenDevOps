#!/usr/bin/env bash
# teardown.sh — stop and remove the stack (containers, networks, and with --volumes the data).
#
#   bash /opt/nod/scripts/teardown.sh            # stop + remove containers and networks, keep data
#   NOD_CONFIRM=yes bash /opt/nod/scripts/teardown.sh --volumes   # also delete every volume (DATA LOSS)
#
# It never touches the host: Docker, ufw and the IMDS block stay in place.
set -euo pipefail

STACK_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SELF_HOST="$STACK_DIR/nod/deployment/self-host"
ENV_FILE="$STACK_DIR/nod/deployment/self-host/.env"
COMPOSE=(docker compose
  -f "$STACK_DIR/nod/deployment/self-host/compose.yaml"
  -f "$SELF_HOST/compose.override.yaml"
  --env-file "$ENV_FILE"
)

[ -f "$ENV_FILE" ] || { echo "ERROR: $ENV_FILE missing" >&2; exit 1; }

if [ "${1:-}" = "--volumes" ]; then
  if [ "${NOD_CONFIRM:-}" != yes ]; then
    echo "This deletes the nod database, workspaces, and browser profile." >&2
    echo "Re-run with: NOD_CONFIRM=yes bash $0 --volumes" >&2
    exit 1
  fi
  "${COMPOSE[@]}" down --volumes --remove-orphans
  docker image prune -f >/dev/null
else
  "${COMPOSE[@]}" down --remove-orphans
fi
echo "== remaining containers"; docker ps --format '{{.Names}}\t{{.Status}}' || true
