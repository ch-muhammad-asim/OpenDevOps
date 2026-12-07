#!/usr/bin/env bash
# Verify live GKE cluster, SonarQube Community Build health, and all 4 sample apps.
set -euo pipefail

ENV_FILE="${ENV_FILE:-${HOME}/.config/sonarqube-poc/sonarqube.env}"
LOCAL_PORT="${LOCAL_PORT:-9000}"
FAIL=0

pass() { printf '  [PASS] %s\n' "$*"; }
fail() { printf '  [FAIL] %s\n' "$*"; FAIL=$((FAIL + 1)); }

echo "==> Checking GKE nodes..."
NODE_STATES="$(kubectl get nodes --no-headers 2>/dev/null | awk '{print $2}' || true)"
NODE_COUNT="$(grep -c . <<<"$NODE_STATES" || true)"
if [[ "$NODE_COUNT" -eq 0 ]]; then
  fail "No GKE nodes returned (wrong kube context or cluster unreachable)"
elif grep -vqx 'Ready' <<<"$NODE_STATES"; then
  fail "Some GKE nodes are not Ready"
else
  pass "All GKE nodes Ready (${NODE_COUNT} nodes)"
fi

echo "==> Checking sonarqube namespace pods..."
kubectl -n sonarqube get pods -o wide
if kubectl -n sonarqube get pod sonarqube-postgres-0 -o jsonpath='{.status.phase}' | grep -qx Running; then
  pass "PostgreSQL pod Running"
else
  fail "PostgreSQL pod not Running"
fi

SQ_READY=$(kubectl -n sonarqube get pods -l app=sonarqube -o jsonpath='{.items[0].status.containerStatuses[0].ready}' 2>/dev/null || echo false)
if [[ "$SQ_READY" == "true" ]]; then
  pass "SonarQube pod Ready"
else
  fail "SonarQube pod not Ready"
fi

echo "==> Checking sample-apps namespace pods & HTTP endpoints..."
kubectl -n sample-apps get pods -o wide
for app in java-app nestjs-app python-app go-app; do
  port=8080
  [[ "$app" == "nestjs-app" ]] && port=3000
  [[ "$app" == "python-app" ]] && port=5000
  if kubectl -n sample-apps get deploy "$app" -o jsonpath='{.status.availableReplicas}' | grep -qx '1'; then
    pass "${app} Deployment available (1/1)"
  else
    fail "${app} Deployment not available"
  fi
  PF_APP_PORT=$((18080 + RANDOM % 1000))
  kubectl -n sample-apps port-forward "svc/${app}" "${PF_APP_PORT}:${port}" >/dev/null 2>&1 &
  PF_APP_PID=$!
  BODY=""
  for _ in $(seq 1 15); do
    BODY=$(curl --max-time 5 -fsS "http://127.0.0.1:${PF_APP_PORT}/health" 2>/dev/null || true)
    [[ -n "$BODY" ]] && break
    sleep 1
  done
  kill "$PF_APP_PID" >/dev/null 2>&1 || true
  if echo "$BODY" | grep -q '"status":"ok"'; then
    pass "${app} /health -> ${BODY}"
  else
    fail "${app} /health failed (got: ${BODY})"
  fi
done

echo "==> Checking SonarQube API & Edition..."
PF_PID=""
cleanup() { if [[ -n "$PF_PID" ]]; then kill "$PF_PID" >/dev/null 2>&1 || true; fi; }
trap cleanup EXIT

if ! curl --max-time 30 -fsS "http://127.0.0.1:${LOCAL_PORT}/api/system/status" >/dev/null 2>&1; then
  kubectl -n sonarqube port-forward svc/sonarqube-sonarqube "${LOCAL_PORT}:9000" >/dev/null 2>&1 &
  PF_PID=$!
  for _ in $(seq 1 30); do
    curl --max-time 5 -fsS "http://127.0.0.1:${LOCAL_PORT}/api/system/status" >/dev/null 2>&1 && break
    sleep 2
  done
fi

SYS_STATUS=$(curl --max-time 30 -fsS "http://127.0.0.1:${LOCAL_PORT}/api/system/status" 2>/dev/null || true)
if [[ -z "$SYS_STATUS" ]]; then
  fail "SonarQube API not reachable through the port-forward on port ${LOCAL_PORT} after 60s"
  echo "==> Summary: failures=${FAIL}"
  exit 1
fi
echo "  System status: ${SYS_STATUS}"
if echo "$SYS_STATUS" | grep -q '"status":"UP"'; then
  pass "SonarQube system UP"
else
  fail "SonarQube system not UP"
fi

if [[ -f "$ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  NAV=$(curl --max-time 30 -fsS -u "${SONAR_ADMIN_USER}:${SONAR_ADMIN_PASSWORD}" "http://127.0.0.1:${LOCAL_PORT}/api/navigation/global")
  EDITION=$(echo "$NAV" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("edition","unknown"))')
  VERSION=$(echo "$NAV" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("version","unknown"))')
  if [[ "$EDITION" == "community" ]]; then
    pass "SonarQube edition=${EDITION} version=${VERSION}"
  else
    fail "SonarQube edition is '${EDITION}', expected 'community' (version ${VERSION})"
  fi
  PROJECTS=$(curl --max-time 30 -fsS -u "${SONAR_ADMIN_USER}:${SONAR_ADMIN_PASSWORD}" "http://127.0.0.1:${LOCAL_PORT}/api/projects/search?ps=50" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(", ".join(c["key"] for c in d.get("components",[])))')
  echo "  Scanned projects: ${PROJECTS:-none}"
else
  fail "Credentials file ${ENV_FILE} not found"
fi

echo "==> Summary: failures=${FAIL}"
[[ "$FAIL" -eq 0 ]]
