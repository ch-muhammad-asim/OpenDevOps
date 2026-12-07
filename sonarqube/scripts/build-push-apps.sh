#!/usr/bin/env bash
# Build all 4 sample application images (linux/amd64) and push to GCP Artifact Registry.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
REGION="${REGION:-us-central1}"
AR_REPO="${AR_REPO:-sonarqube-apps}"
TAG="${TAG:-1.0.0}"
REGISTRY="${REGION}-docker.pkg.dev/${PROJECT_ID}/${AR_REPO}"

if [[ $# -gt 0 ]]; then
  APPS=("$@")
else
  APPS=(java-app nestjs-app python-app go-app)
fi

[[ -n "$PROJECT_ID" ]] || { echo "PROJECT_ID is not set" >&2; exit 1; }

if ! gcloud artifacts repositories describe "$AR_REPO" --location="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1; then
  echo "Creating Artifact Registry repository $AR_REPO in $REGION..."
  gcloud artifacts repositories create "$AR_REPO" \
    --repository-format=docker \
    --location="$REGION" \
    --project="$PROJECT_ID"
fi

gcloud auth configure-docker "${REGION}-docker.pkg.dev" --quiet >/dev/null

for app in "${APPS[@]}"; do
  APP_DIR="${ROOT}/apps/${app}"
  [[ -f "${APP_DIR}/Dockerfile" ]] || { echo "Missing Dockerfile in ${APP_DIR}" >&2; exit 1; }
  echo "==> Building & pushing ${app}:${TAG} -> ${REGISTRY}/${app}:${TAG}"
  docker buildx build --platform linux/amd64 --provenance=false \
    -t "${REGISTRY}/${app}:${TAG}" --push "${APP_DIR}"
done

echo "All images pushed to ${REGISTRY}"
