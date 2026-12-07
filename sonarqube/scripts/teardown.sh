#!/usr/bin/env bash
# Tear down the GKE cluster and Artifact Registry repository created for the POC.
set -euo pipefail

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
ZONE="${ZONE:-us-central1-a}"
REGION="${REGION:-us-central1}"
CLUSTER_NAME="${CLUSTER_NAME:-sonarqube-poc}"
AR_REPO="${AR_REPO:-sonarqube-apps}"

[[ -n "$PROJECT_ID" ]] || { echo "PROJECT_ID is not set" >&2; exit 1; }

if gcloud container clusters describe "$CLUSTER_NAME" --project="$PROJECT_ID" --zone="$ZONE" >/dev/null 2>&1; then
  gcloud container clusters delete "$CLUSTER_NAME" --project="$PROJECT_ID" --zone="$ZONE" --quiet
fi

if gcloud artifacts repositories describe "$AR_REPO" --location="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1; then
  gcloud artifacts repositories delete "$AR_REPO" --location="$REGION" --project="$PROJECT_ID" --quiet
fi

echo "Teardown complete."
