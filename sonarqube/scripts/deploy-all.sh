#!/usr/bin/env bash
# End-to-end idempotent deployment for the SonarQube Community POC on GKE:
#   1. GKE cluster + Artifact Registry
#   2. Build & push 4 sample apps (Java, NestJS, Python, Go)
#   3. PostgreSQL + official SonarQube Helm chart (Community Build, free)
#   4. Deploy 4 sample apps (pinned by image digest)
#   5. Rotate default admin password & generate scanner token in ~/.config/sonarqube-poc/sonarqube.env
set -euo pipefail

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

echo "==> 1/6 Ensuring GKE cluster & Artifact Registry..."
PROJECT_ID="$PROJECT_ID" ZONE="$ZONE" REGION="$REGION" CLUSTER_NAME="$CLUSTER_NAME" AR_REPO="$AR_REPO" \
  "${ROOT}/infra/create-cluster.sh"

echo "==> 2/6 Building & pushing sample app images..."
PROJECT_ID="$PROJECT_ID" REGION="$REGION" AR_REPO="$AR_REPO" TAG="$TAG" \
  "${ROOT}/scripts/build-push-apps.sh"

echo "==> 3/6 Applying namespaces & NetworkPolicies..."
kubectl apply -f "${ROOT}/k8s/namespaces.yaml"
# NetworkPolicy ipBlocks default to the node subnet / pod range of infra/create-cluster.sh; override both
# with NODE_CIDR / POD_CIDR when the cluster uses other ranges (gcloud container clusters describe ...).
sed -e "s#10.128.0.0/20#${NODE_CIDR:-10.128.0.0/20}#g" -e "s#10.96.0.0/14#${POD_CIDR:-10.96.0.0/14}#g" \
  "${ROOT}/k8s/network-policies.yaml" | kubectl apply -f -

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

echo "==> Initializing SonarQube admin credentials & scanner token..."
PF_PID=""
cleanup() {
  if [[ -n "$PF_PID" ]]; then kill "$PF_PID" >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT

kubectl -n sonarqube port-forward svc/sonarqube-sonarqube "${LOCAL_PORT}:9000" >/dev/null 2>&1 &
PF_PID=$!

for _ in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:${LOCAL_PORT}/api/system/status" 2>/dev/null | grep -q '"status":"UP"'; then
    break
  fi
  sleep 2
done

if [[ -f "$ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$ENV_FILE"
fi
ADMIN_PASSWORD="${SONAR_ADMIN_PASSWORD:-}"
if [[ -z "$ADMIN_PASSWORD" ]]; then
  ADMIN_PASSWORD="Sq!$(openssl rand -hex 10)Az9"
fi

if curl -fsS -u "admin:admin" "http://127.0.0.1:${LOCAL_PORT}/api/authentication/validate" | grep -q '"valid":true'; then
  curl -fsS -u "admin:admin" -X POST \
    "http://127.0.0.1:${LOCAL_PORT}/api/users/change_password" \
    --data-urlencode "login=admin" \
    --data-urlencode "previousPassword=admin" \
    --data-urlencode "password=${ADMIN_PASSWORD}" >/dev/null
  echo "Default admin password rotated."
fi

SONAR_TOKEN="${SONAR_TOKEN:-}"
if [[ -z "$SONAR_TOKEN" ]]; then
  curl -fsS -u "admin:${ADMIN_PASSWORD}" -X POST \
    "http://127.0.0.1:${LOCAL_PORT}/api/user_tokens/revoke" \
    --data-urlencode "name=sonarqube-poc-scanner" >/dev/null 2>&1 || true
  SONAR_TOKEN=$(curl -fsS -u "admin:${ADMIN_PASSWORD}" -X POST \
    "http://127.0.0.1:${LOCAL_PORT}/api/user_tokens/generate" \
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
