#!/usr/bin/env bash
# End-to-end idempotent deployment for the SonarQube Community POC on GKE:
#   1. GKE cluster + Artifact Registry
#   2. Build & push 4 sample apps (Java, NestJS, Python, Go)
#   3. PostgreSQL + official SonarQube Helm chart (Community Build, free)
#   4. Deploy 4 sample apps (pinned by image digest)
#   5. Rotate default admin password & generate scanner token in ~/.config/sonarqube-poc/sonarqube.env
# Usage: scripts/deploy-all.sh                      full idempotent deploy
#        scripts/deploy-all.sh --check-credentials  read-only: validate the stored admin password and token
set -euo pipefail

CHECK_ONLY=0
[[ "${1:-}" == "--check-credentials" ]] && CHECK_ONLY=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
ZONE="${ZONE:-us-central1-a}"
REGION="${REGION:-us-central1}"
CLUSTER_NAME="${CLUSTER_NAME:-sonarqube-poc}"
AR_REPO="${AR_REPO:-sonarqube-apps}"
TAG="${TAG:-1.0.0}"
CHART_VERSION="${CHART_VERSION:-2026.5.1008}"
CRED_DIR="${HOME}/.config/sonarqube-poc"
ENV_FILE="${ENV_FILE:-${CRED_DIR}/sonarqube.env}"
LOCAL_PORT="${LOCAL_PORT:-9000}"

[[ -n "$PROJECT_ID" ]] || { echo "PROJECT_ID is not set" >&2; exit 1; }
mkdir -p "$CRED_DIR"
chmod 700 "$CRED_DIR"

if [[ $CHECK_ONLY -eq 0 ]]; then
echo "==> 1/6 Ensuring GKE cluster & Artifact Registry..."
PROJECT_ID="$PROJECT_ID" ZONE="$ZONE" REGION="$REGION" CLUSTER_NAME="$CLUSTER_NAME" AR_REPO="$AR_REPO" \
  "${ROOT}/infra/create-cluster.sh"

echo "==> 2/6 Building & pushing sample app images..."
PROJECT_ID="$PROJECT_ID" REGION="$REGION" AR_REPO="$AR_REPO" TAG="$TAG" \
  "${ROOT}/scripts/build-push-apps.sh"

echo "==> 3/6 Applying namespaces & NetworkPolicies..."
kubectl apply -f "${ROOT}/k8s/namespaces.yaml"
kubectl apply -f "${ROOT}/k8s/network-policies.yaml"

echo "==> 4/6 Ensuring SonarQube Secrets & PostgreSQL..."
if ! kubectl -n sonarqube get secret sonarqube-db-creds >/dev/null 2>&1; then
  DB_PASS="$(openssl rand -hex 20)"
  kubectl -n sonarqube create secret generic sonarqube-db-creds --from-literal=password="$DB_PASS" >/dev/null
fi
if ! kubectl -n sonarqube get secret sonarqube-monitoring >/dev/null 2>&1; then
  MON_PASS="$(openssl rand -hex 16)"
  kubectl -n sonarqube create secret generic sonarqube-monitoring --from-literal=passcode="$MON_PASS" >/dev/null
fi

kubectl apply -f "${ROOT}/helm/postgres.yaml"
kubectl -n sonarqube rollout status statefulset/sonarqube-postgres --timeout=240s

echo "==> 5/6 Installing/upgrading SonarQube Community Build (chart ${CHART_VERSION})..."
helm repo add sonarqube https://SonarSource.github.io/helm-chart-sonarqube >/dev/null 2>&1 || true
helm repo update sonarqube >/dev/null
helm upgrade --install sonarqube sonarqube/sonarqube \
  --version "$CHART_VERSION" \
  --namespace sonarqube \
  -f "${ROOT}/helm/values-community.yaml" \
  --wait --timeout 15m

echo "==> 6/6 Deploying 4 sample apps (digest-pinned)..."
REGISTRY="${REGION}-docker.pkg.dev/${PROJECT_ID}/${AR_REPO}"
declare -A PLACEHOLDERS=(
  [java-app]="IMAGE_JAVA_APP"
  [nestjs-app]="IMAGE_NESTJS_APP"
  [python-app]="IMAGE_PYTHON_APP"
  [go-app]="IMAGE_GO_APP"
)
for app in java-app nestjs-app python-app go-app; do
  digest=$(gcloud artifacts docker images describe "${REGISTRY}/${app}:${TAG}" \
    --format='value(image_summary.digest)')
  [[ "$digest" == sha256:* ]] || { echo "Missing digest for ${app}:${TAG}" >&2; exit 1; }
  sed "s#${PLACEHOLDERS[$app]}#${REGISTRY}/${app}@${digest}#g" \
    "${ROOT}/k8s/apps/${app}.yaml" | kubectl apply -f -
done

for app in java-app nestjs-app python-app go-app; do
  kubectl -n sample-apps rollout status "deployment/${app}" --timeout=180s
done
fi # CHECK_ONLY

echo "==> Initializing SonarQube admin credentials & scanner token..."
PF_PID=""
cleanup() {
  if [[ -n "$PF_PID" ]]; then kill "$PF_PID" >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT

SONAR="http://127.0.0.1:${LOCAL_PORT}"
CURL=(curl -sS --max-time 20)

kubectl -n sonarqube port-forward svc/sonarqube-sonarqube "${LOCAL_PORT}:9000" >/dev/null 2>&1 &
PF_PID=$!

# Wait up to 5 minutes for SonarQube to report UP; fail instead of continuing with a dead API.
STATUS_UP=0
for _ in $(seq 1 60); do
  if "${CURL[@]}" "${SONAR}/api/system/status" 2>/dev/null | grep -q '"status":"UP"'; then
    STATUS_UP=1
    break
  fi
  sleep 5
done
if [[ $STATUS_UP -ne 1 ]]; then
  echo "SonarQube did not report status UP on ${SONAR} within 5 minutes." >&2
  exit 1
fi

# valid_login USER PASS -> 0 if SonarQube accepts the credentials (a token is passed as USER with empty PASS).
valid_login() {
  local out
  out="$("${CURL[@]}" -u "$1:$2" "${SONAR}/api/authentication/validate")" || {
    echo "Cannot reach ${SONAR}/api/authentication/validate" >&2; exit 1; }
  grep -q '"valid":true' <<<"$out"
}

if [[ -f "$ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$ENV_FILE"
fi
ADMIN_PASSWORD="${SONAR_ADMIN_PASSWORD:-}"
SONAR_TOKEN="${SONAR_TOKEN:-}"

if [[ $CHECK_ONLY -eq 1 ]]; then
  rc=0
  if [[ -n "$ADMIN_PASSWORD" ]] && valid_login admin "$ADMIN_PASSWORD"; then echo "Stored admin password: valid"
  else echo "Stored admin password: INVALID or missing" >&2; rc=1; fi
  if [[ -n "$SONAR_TOKEN" ]] && valid_login "$SONAR_TOKEN" ""; then echo "Stored scanner token: valid"
  else echo "Stored scanner token: INVALID or missing (a full deploy regenerates it)" >&2; rc=1; fi
  exit "$rc"
fi

if valid_login admin admin; then
  # Fresh install: rotate the default password (keep a stored one if present, else generate).
  [[ -n "$ADMIN_PASSWORD" ]] || ADMIN_PASSWORD="Sq!$(openssl rand -hex 10)Az9"
  "${CURL[@]}" -f -u "admin:admin" -X POST "${SONAR}/api/users/change_password" \
    --data-urlencode "login=admin" \
    --data-urlencode "previousPassword=admin" \
    --data-urlencode "password=${ADMIN_PASSWORD}" >/dev/null
  echo "Default admin password rotated."
elif [[ -z "$ADMIN_PASSWORD" ]] || ! valid_login admin "$ADMIN_PASSWORD"; then
  echo "The admin password in ${ENV_FILE} is missing or rejected by SonarQube, and the default one is disabled." >&2
  echo "Reset it in SonarQube (or restore the env file) and re-run; not overwriting the credentials file." >&2
  exit 1
fi

if [[ -n "$SONAR_TOKEN" ]] && valid_login "$SONAR_TOKEN" ""; then
  echo "Stored scanner token is valid; reusing it."
else
  echo "Scanner token missing or invalid; generating a new one."
  "${CURL[@]}" -u "admin:${ADMIN_PASSWORD}" -X POST "${SONAR}/api/user_tokens/revoke" \
    --data-urlencode "name=sonarqube-poc-scanner" >/dev/null 2>&1 || true
  SONAR_TOKEN=$("${CURL[@]}" -f -u "admin:${ADMIN_PASSWORD}" -X POST "${SONAR}/api/user_tokens/generate" \
    --data-urlencode "name=sonarqube-poc-scanner" \
    --data-urlencode "type=GLOBAL_ANALYSIS_TOKEN" | python3 -c 'import sys,json; print(json.load(sys.stdin)["token"])')
fi

umask 077
cat > "$ENV_FILE" <<EOF
SONAR_HOST_URL=http://127.0.0.1:${LOCAL_PORT}
SONAR_ADMIN_USER=admin
SONAR_ADMIN_PASSWORD=${ADMIN_PASSWORD}
SONAR_TOKEN=${SONAR_TOKEN}
EOF
chmod 600 "$ENV_FILE"

echo "Deployment complete. Credentials saved to ${ENV_FILE} (mode 600)."
