#!/usr/bin/env bash
# Reproduce a green Python baseline: accept the two pre-existing Python findings as False Positive.
# Without this, a fresh deploy cannot reach the green baseline recorded in POC-RESULTS.md.
# Idempotent and retry-safe: an issue already marked False Positive without a justification comment
# gets the comment; a missing project is skipped silently. Auth or network failures are reported and
# make the script exit non-zero, so they can never be mistaken for "project does not exist yet".
# Usage: scripts/triage-baseline.sh [project-key]   (default: python-app-development)
set -euo pipefail

ENV_FILE="${ENV_FILE:-${HOME}/.config/sonarqube-poc/sonarqube.env}"
LOCAL_PORT="${LOCAL_PORT:-9000}"
PROJECT_KEY="${1:-${PROJECT_KEY:-python-app-development}}"

[[ -f "$ENV_FILE" ]] || { echo "Missing $ENV_FILE. Run scripts/deploy-all.sh first." >&2; exit 1; }
# shellcheck disable=SC1090
source "$ENV_FILE"

SONAR_URL="http://127.0.0.1:${LOCAL_PORT}"

PF_PID=""
cleanup() {
  if [[ -n "$PF_PID" ]]; then kill "$PF_PID" >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT

if ! curl --max-time 30 -fsS "${SONAR_URL}/api/system/status" >/dev/null 2>&1; then
  kubectl -n sonarqube port-forward svc/sonarqube-sonarqube "${LOCAL_PORT}:9000" >/dev/null 2>&1 &
  PF_PID=$!
  PF_UP=0
  for _ in $(seq 1 30); do
    if curl --max-time 5 -fsS "${SONAR_URL}/api/system/status" 2>/dev/null | grep -q '"status":"UP"'; then
      PF_UP=1
      break
    fi
    sleep 2
  done
  if [[ $PF_UP -ne 1 ]]; then
    echo "SonarQube is not UP through the port-forward on port ${LOCAL_PORT} after 60s; aborting." >&2
    exit 1
  fi
fi

die() { echo "triage-baseline: $*" >&2; exit 1; }

# Every API call checks curl's own exit code (connection refused, timeout, DNS ...) and the HTTP status.
# http_get PATH -> prints body; aborts on curl failure or non-200.
http_get() {
  local body code rc=0
  body="$(mktemp)"
  code="$(curl --max-time 30 -sS -o "$body" -w '%{http_code}' -u "${SONAR_ADMIN_USER}:${SONAR_ADMIN_PASSWORD}" "${SONAR_URL}$1")" || rc=$?
  if [[ $rc -ne 0 ]]; then rm -f "$body"; die "curl failed (exit ${rc}) for GET $1"; fi
  if [[ "$code" != "200" ]]; then rm -f "$body"; die "HTTP ${code} for GET $1"; fi
  cat "$body"; rm -f "$body"
}
api_post() {
  local rc=0
  curl --max-time 30 -fsS -o /dev/null -u "${SONAR_ADMIN_USER}:${SONAR_ADMIN_PASSWORD}" -X POST "${SONAR_URL}$1" || rc=$?
  [[ $rc -eq 0 ]] || die "curl failed (exit ${rc}) for POST $1"
}
# json_eval EXPR <<<"$json" -> runs a python expression over the parsed JSON (variable d); aborts on parse errors.
json_eval() {
  local out rc=0
  out="$(python3 -c "import sys,json,os; d=json.load(sys.stdin); print($1)")" || rc=$?
  [[ $rc -eq 0 ]] || die "could not parse the API response (python exit ${rc})"
  printf '%s\n' "$out"
}

# Only a 404 means "project does not exist yet". Any other status (401 auth, 5xx) or a curl failure
# (connection refused, timeout) is a real failure and must not be swallowed.
project_rc=0
project_code="$(curl --max-time 30 -sS -o /dev/null -w '%{http_code}' -u "${SONAR_ADMIN_USER}:${SONAR_ADMIN_PASSWORD}" \
  "${SONAR_URL}/api/components/show?component=${PROJECT_KEY}")" || project_rc=$?
[[ $project_rc -eq 0 ]] || die "cannot reach ${SONAR_URL} (curl exit ${project_rc}); check the port-forward."
case "$project_code" in
  200) ;;
  404) exit 0 ;;
  *) die "cannot query ${PROJECT_KEY} (HTTP ${project_code}); check the admin credentials in ${ENV_FILE}." ;;
esac

# Justifications: the same reasoning used when the POC accepted these two findings.
declare -A JUSTIFICATION=(
  ["python:S4502"]="False Positive: stateless JSON API - no sessions or forms, so CSRF protection is not applicable."
  ["python:S8392"]="False Positive: binding 0.0.0.0 is required inside the container; the service is ClusterIP-only with no Ingress."
)

quote() { python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$1"; }

TRIAGED=0
for rule in python:S4502 python:S8392; do
  json="$(http_get "/api/issues/search?componentKeys=${PROJECT_KEY}&rules=${rule}&issueStatuses=OPEN,CONFIRMED&ps=100")"
  keys="$(json_eval '" ".join(i["key"] for i in d["issues"])' <<<"$json")"
  for key in $keys; do
    api_post "/api/issues/do_transition?issue=${key}&transition=falsepositive"
    api_post "/api/issues/add_comment?issue=${key}&text=$(quote "${JUSTIFICATION[$rule]}")"
    echo "Triaged ${PROJECT_KEY}: ${rule} (${key}) -> False Positive, justification recorded"
    TRIAGED=$((TRIAGED + 1))
  done
done

# Retry-safe: an earlier run may have transitioned the issue but lost our justification comment.
# Only our own justification text counts; an unrelated comment does not.
for rule in python:S4502 python:S8392; do
  json="$(http_get "/api/issues/search?componentKeys=${PROJECT_KEY}&rules=${rule}&issueStatuses=FALSE_POSITIVE&ps=100&additionalFields=comments")"
  missing="$(JUSTIFICATION_TEXT="${JUSTIFICATION[$rule]}" json_eval '" ".join(i["key"] for i in d["issues"] if not any(os.environ["JUSTIFICATION_TEXT"] in (c.get("markdown") or c.get("htmlText") or "") for c in i.get("comments") or []))' <<<"$json")"
  for key in $missing; do
    api_post "/api/issues/add_comment?issue=${key}&text=$(quote "${JUSTIFICATION[$rule]}")"
    echo "Added missing justification comment to ${PROJECT_KEY}: ${rule} (${key})"
    TRIAGED=$((TRIAGED + 1))
  done
done

if [[ $TRIAGED -gt 0 ]]; then
  json="$(http_get "/api/qualitygates/project_status?projectKey=${PROJECT_KEY}")"
  echo "Quality gate after triage: $(json_eval 'd["projectStatus"]["status"]' <<<"$json")"
fi
