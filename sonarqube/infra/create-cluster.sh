#!/usr/bin/env bash
# Create the GKE cluster and Artifact Registry repository for the SonarQube Community POC (idempotent).
# Sized for a small footprint: 3 x e2-standard-2 (6 vCPU / 24 GB total), 50 GB pd-standard per node.
set -euo pipefail

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
ZONE="${ZONE:-us-central1-a}"
REGION="${REGION:-us-central1}"
CLUSTER_NAME="${CLUSTER_NAME:-sonarqube-poc}"
AR_REPO="${AR_REPO:-sonarqube-apps}"
RELEASE_CHANNEL="${RELEASE_CHANNEL:-regular}"
MACHINE_TYPE="${MACHINE_TYPE:-e2-standard-2}"
NUM_NODES="${NUM_NODES:-3}"
DISK_TYPE="${DISK_TYPE:-pd-standard}"
DISK_SIZE="${DISK_SIZE:-50}"
# Pod range pinned (instead of GKE auto-allocation) so k8s/network-policies.yaml can name it exactly.
# Nodes use the default VPC subnet of $REGION (us-central1 auto-mode: 10.128.0.0/20).
POD_CIDR="${POD_CIDR:-10.96.0.0/14}"
if [[ -z "${AUTHORIZED_NETWORKS:-}" ]]; then
  PUBLIC_IP="$(curl -fsS --max-time 10 https://ifconfig.me 2>/dev/null || true)"
  if [[ -z "$PUBLIC_IP" ]]; then
    echo "Could not determine your public IP from ifconfig.me. Set AUTHORIZED_NETWORKS=<cidr>[,<cidr>] explicitly." >&2
    exit 1
  fi
  AUTHORIZED_NETWORKS="${PUBLIC_IP}/32"
fi

[ -n "$PROJECT_ID" ] || { echo "PROJECT_ID is not set" >&2; exit 1; }

echo "Enabling required GCP APIs on project $PROJECT_ID..."
gcloud services enable container.googleapis.com compute.googleapis.com artifactregistry.googleapis.com \
  --project="$PROJECT_ID"

if gcloud artifacts repositories describe "$AR_REPO" --location="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1; then
  echo "Artifact Registry repository $AR_REPO already exists"
else
  echo "Creating Artifact Registry repository $AR_REPO in $REGION..."
  gcloud artifacts repositories create "$AR_REPO" \
    --repository-format=docker \
    --location="$REGION" \
    --project="$PROJECT_ID" \
    --description="Sample applications for SonarQube POC"
fi

if gcloud container clusters describe "$CLUSTER_NAME" --project="$PROJECT_ID" --zone="$ZONE" >/dev/null 2>&1; then
  echo "GKE cluster $CLUSTER_NAME already exists"
else
  echo "Creating GKE cluster $CLUSTER_NAME ($NUM_NODES x $MACHINE_TYPE in $ZONE)..."
  gcloud container clusters create "$CLUSTER_NAME" \
    --project="$PROJECT_ID" \
    --zone="$ZONE" \
    --release-channel="$RELEASE_CHANNEL" \
    --machine-type="$MACHINE_TYPE" \
    --num-nodes="$NUM_NODES" \
    --disk-type="$DISK_TYPE" \
    --disk-size="$DISK_SIZE" \
    --image-type=COS_CONTAINERD \
    --enable-ip-alias \
    --cluster-ipv4-cidr="$POD_CIDR" \
    --enable-dataplane-v2 \
    --workload-pool="${PROJECT_ID}.svc.id.goog" \
    --workload-metadata=GKE_METADATA \
    --enable-master-authorized-networks \
    --master-authorized-networks="$AUTHORIZED_NETWORKS" \
    --logging=SYSTEM \
    --monitoring=SYSTEM
fi

gcloud container clusters get-credentials "$CLUSTER_NAME" --project="$PROJECT_ID" --zone="$ZONE"
kubectl get nodes -o wide
