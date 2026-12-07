#!/usr/bin/env bash
# Tear down the GKE cluster and Artifact Registry repository created for the POC.
# A resource that does not exist (gcloud NOT_FOUND) is skipped; any other describe/delete failure
# (permissions, wrong project, API disabled, network) stops the script with a non-zero exit.
set -euo pipefail

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
ZONE="${ZONE:-us-central1-a}"
REGION="${REGION:-us-central1}"
CLUSTER_NAME="${CLUSTER_NAME:-sonarqube-poc}"
AR_REPO="${AR_REPO:-sonarqube-apps}"

[[ -n "$PROJECT_ID" ]] || { echo "PROJECT_ID is not set" >&2; exit 1; }

echo "Teardown target:"
echo "  project:  ${PROJECT_ID}"
echo "  cluster:  ${CLUSTER_NAME} (zone ${ZONE})"
echo "  registry: ${AR_REPO} (Artifact Registry, ${REGION})"

DELETED=()

# exists KIND -- gcloud describe args...: 0 = exists, 1 = NOT_FOUND, anything else aborts.
exists() {
  local kind="$1" err rc=0
  shift 2
  err="$(gcloud "$@" --format='value(name)' 2>&1 >/dev/null)" || rc=$?
  if [[ $rc -eq 0 ]]; then return 0; fi
  if grep -qE 'NOT_FOUND|not found|404' <<<"$err"; then
    echo "  ${kind} not found - skipping."
    return 1
  fi
  echo "Cannot check ${kind} (gcloud exit ${rc}): ${err}" >&2
  exit "$rc"
}

if exists "cluster ${CLUSTER_NAME}" -- container clusters describe "$CLUSTER_NAME" --project="$PROJECT_ID" --zone="$ZONE"; then
  echo "Deleting GKE cluster ${CLUSTER_NAME} in ${PROJECT_ID}/${ZONE}..."
  gcloud container clusters delete "$CLUSTER_NAME" --project="$PROJECT_ID" --zone="$ZONE" --quiet
  DELETED+=("GKE cluster ${CLUSTER_NAME}")
fi

if exists "registry ${AR_REPO}" -- artifacts repositories describe "$AR_REPO" --location="$REGION" --project="$PROJECT_ID"; then
  echo "Deleting Artifact Registry repository ${AR_REPO} in ${PROJECT_ID}/${REGION}..."
  gcloud artifacts repositories delete "$AR_REPO" --location="$REGION" --project="$PROJECT_ID" --quiet
  DELETED+=("Artifact Registry repository ${AR_REPO}")
fi

if [[ ${#DELETED[@]} -eq 0 ]]; then
  echo "Teardown complete: nothing to delete."
else
  echo "Teardown complete. Deleted:"
  printf '  - %s\n' "${DELETED[@]}"
fi
