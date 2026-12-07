#!/usr/bin/env bash
# Run SonarScanner against a local application directory and wait for Quality Gate result.
# Usage: scripts/scan-app.sh <app-dir> <project-key> [extra-sonar-args...]
set -euo pipefail

APP_DIR="${1:?Usage: scan-app.sh <app-dir> <project-key> [extra-args...]}"
PROJECT_KEY="${2:?Usage: scan-app.sh <app-dir> <project-key> [extra-args...]}"
shift 2

ENV_FILE="${ENV_FILE:-${HOME}/.config/sonarqube-poc/sonarqube.env}"
[[ -f "$ENV_FILE" ]] || { echo "Missing $ENV_FILE. Run scripts/deploy-all.sh first." >&2; exit 1; }
# shellcheck disable=SC1090
source "$ENV_FILE"

SONAR_URL="${SONAR_HOST_URL:-http://127.0.0.1:9000}"
APP_ABS="$(cd "$APP_DIR" && pwd)"

CACHE_DIR="${SONAR_CACHE_DIR:-${TMPDIR:-/tmp}/sonar-cache}"
mkdir -p "$CACHE_DIR"

if [[ -f "${APP_ABS}/pom.xml" ]]; then
  echo "==> Compiling Java app with Maven before Sonar scan (${PROJECT_KEY})..."
  docker run --rm --user "$(id -u):$(id -g)" --tmpfs /tmp:rw,exec,mode=1777 --network host \
    -v "${APP_ABS}:/workspace" \
    -w /workspace \
    -e MAVEN_CONFIG=/tmp/.m2 \
    maven:3.9-eclipse-temurin-21 \
    mvn -B -q -Dmaven.repo.local=/tmp/.m2 test-compile
fi

echo "==> Running SonarScanner for projectKey=${PROJECT_KEY}..."
docker run --rm --user "$(id -u):$(id -g)" --tmpfs /tmp:rw,exec,mode=1777 --network host \
  -v "${APP_ABS}:/usr/src" \
  -v "${CACHE_DIR}:/opt/sonar-cache" \
  -e SONAR_HOST_URL="${SONAR_URL}" \
  -e SONAR_TOKEN="${SONAR_TOKEN}" \
  -e SONAR_USER_HOME=/opt/sonar-cache \
  sonarsource/sonar-scanner-cli:11 \
  -Dsonar.projectKey="${PROJECT_KEY}" \
  -Dsonar.projectName="${PROJECT_KEY}" \
  -Dsonar.working.directory=/tmp/.scannerwork \
  -Dsonar.qualitygate.wait=true \
  -Dsonar.qualitygate.timeout=180 \
  "$@"
