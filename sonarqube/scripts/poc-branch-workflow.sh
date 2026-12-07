#!/usr/bin/env bash
# Live POC: Test whether free SonarQube Community Build supports a multi-branch -> QA -> fix -> merge-to-development workflow.
# Tests:
#   1. Native -Dsonar.branch.name on Community Build (expected: rejected, paid Developer+ feature)
#   2. Project-per-branch workaround (-Dsonar.projectKey=<app>-<branch>) across feature branches -> fix -> merge -> development
#   3. Shared single projectKey pitfall (feature branch overwrites development)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${ENV_FILE:-${HOME}/.config/sonarqube-poc/sonarqube.env}"
WORKDIR="${WORKDIR:-}"
LOCAL_PORT="${LOCAL_PORT:-9000}"

[[ -f "$ENV_FILE" ]] || { echo "Missing $ENV_FILE. Run scripts/deploy-all.sh first." >&2; exit 1; }
# shellcheck disable=SC1090
source "$ENV_FILE"

PF_PID=""
OWN_WORKDIR=0
cleanup() {
  if [[ -n "$PF_PID" ]]; then kill "$PF_PID" >/dev/null 2>&1 || true; fi
  if [[ "$OWN_WORKDIR" == "1" && -n "$WORKDIR" ]]; then rm -rf "$WORKDIR"; fi
}
trap cleanup EXIT

if ! curl --max-time 30 -fsS "http://127.0.0.1:${LOCAL_PORT}/api/system/status" >/dev/null 2>&1; then
  kubectl -n sonarqube port-forward svc/sonarqube-sonarqube "${LOCAL_PORT}:9000" >/dev/null 2>&1 &
  PF_PID=$!
  PF_UP=0
  for _ in $(seq 1 30); do
    if curl --max-time 5 -fsS "http://127.0.0.1:${LOCAL_PORT}/api/system/status" 2>/dev/null | grep -q '"status":"UP"'; then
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

SONAR_URL="http://127.0.0.1:${LOCAL_PORT}"
export SONAR_HOST_URL="$SONAR_URL"

# Ensure a strict overall-code Quality Gate exists for single-scan feature-branch projects.
# SonarQube copies the built-in "new code" conditions (new_coverage, new_violations, ...) into every new
# gate. Branch projects are scanned once and have no new-code baseline, so those conditions would fail
# clean branches (e.g. new_coverage=0%). The gate is therefore normalized on every run to exactly three
# overall-code conditions: bugs=0, vulnerabilities=0, security hotspots reviewed=100%.
ensure_strict_qg() {
  local qg_name="POC-Strict-Overall"
  local auth=(-u "${SONAR_ADMIN_USER}:${SONAR_ADMIN_PASSWORD}")
  local existing
  existing=$(curl --max-time 30 -fsS "${auth[@]}" "${SONAR_URL}/api/qualitygates/list" | \
    python3 -c "import sys,json; g=[x for x in json.load(sys.stdin)['qualitygates'] if x['name']=='${qg_name}']; print(g[0]['name'] if g else '')")
  if [[ -z "$existing" ]]; then
    curl --max-time 30 -fsS "${auth[@]}" -X POST "${SONAR_URL}/api/qualitygates/create" --data-urlencode "name=${qg_name}" >/dev/null
    echo "Created Quality Gate: ${qg_name}"
  fi

  local wanted="bugs:GT:0 vulnerabilities:GT:0 security_hotspots_reviewed:LT:100"
  local conditions id metric op error
  conditions=$(curl --max-time 30 -fsS "${auth[@]}" -G "${SONAR_URL}/api/qualitygates/show" --data-urlencode "name=${qg_name}" | \
    python3 -c 'import sys,json; [print(c["id"], c["metric"], c["op"], c["error"]) for c in json.load(sys.stdin).get("conditions", [])]')
  # Drop every condition that is not one of the three wanted ones (inherited new_* conditions included).
  while read -r id metric op error; do
    [[ -z "${id:-}" ]] && continue
    if [[ " ${wanted} " != *" ${metric}:${op}:${error} "* ]]; then
      curl --max-time 30 -fsS "${auth[@]}" -X POST "${SONAR_URL}/api/qualitygates/delete_condition" --data-urlencode "id=${id}" >/dev/null
      echo "  removed gate condition ${metric} ${op} ${error}"
    fi
  done <<<"$conditions"
  # Add any wanted condition that is missing.
  local cond
  for cond in $wanted; do
    IFS=: read -r metric op error <<<"$cond"
    if ! grep -qE "^[^ ]+ ${metric} ${op} ${error}\$" <<<"$conditions"; then
      curl --max-time 30 -fsS "${auth[@]}" -X POST "${SONAR_URL}/api/qualitygates/create_condition" \
        --data-urlencode "gateName=${qg_name}" --data-urlencode "metric=${metric}" \
        --data-urlencode "op=${op}" --data-urlencode "error=${error}" >/dev/null
    fi
  done
  curl --max-time 30 -fsS "${auth[@]}" -X POST "${SONAR_URL}/api/qualitygates/set_as_default" --data-urlencode "name=${qg_name}" >/dev/null
  echo "Default Quality Gate: ${qg_name} (bugs=0, vulnerabilities=0, security_hotspots_reviewed=100%; no new-code conditions)"
}

query_project_summary() {
  local pkey="$1"
  python3 - "$SONAR_URL" "$SONAR_ADMIN_USER" "$SONAR_ADMIN_PASSWORD" "$pkey" <<'PY'
import json, sys, urllib.request, base64

url, user, pw, key = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
auth = base64.b64encode(f"{user}:{pw}".encode()).decode()
def get(path):
    req = urllib.request.Request(f"{url}{path}", headers={"Authorization": f"Basic {auth}"})
    with urllib.request.urlopen(req, timeout=15) as r:
        return json.loads(r.read().decode())

qg = get(f"/api/qualitygates/project_status?projectKey={key}")["projectStatus"]["status"]
issues = get(f"/api/issues/search?componentKeys={key}&resolved=false&ps=100")
hotspots = get(f"/api/hotspots/search?project={key}&status=TO_REVIEW&ps=100")
print(f"projectKey={key} | QG={qg} | open_issues={issues['total']} | hotspots_to_review={hotspots['paging']['total']}")
for iss in issues.get("issues", [])[:5]:
    print(f"   - issue [{iss.get('severity')}/{iss.get('type')}] {iss.get('rule')}: {iss.get('message')}")
for hs in hotspots.get("hotspots", [])[:5]:
    print(f"   - hotspot [{hs.get('vulnerabilityProbability')}] {hs.get('ruleKey')}: {hs.get('message')}")
PY
}

run_scan() {
  local app_dir="$1"
  local pkey="$2"
  shift 2
  local cache_dir="${SONAR_CACHE_DIR:-${TMPDIR:-/tmp}/sonar-cache}"
  mkdir -p "$cache_dir"
  if [[ -f "${app_dir}/pom.xml" ]]; then
    docker run --rm --user "$(id -u):$(id -g)" --tmpfs /tmp:rw,exec,mode=1777 --network host -v "${app_dir}:/workspace" -w /workspace \
      -e MAVEN_CONFIG=/tmp/.m2 \
      maven:3.9-eclipse-temurin-21 mvn -B -q -Dmaven.repo.local=/tmp/.m2 test-compile || {
        # Explicit return: callers use `run_scan ... || rc=$?`, which disables `set -e` inside this function.
        local mvn_rc=$?
        echo "Maven test-compile failed (exit ${mvn_rc}) in ${app_dir}; not scanning." >&2
        return "$mvn_rc"
      }
  fi
  docker run --rm --user "$(id -u):$(id -g)" --tmpfs /tmp:rw,exec,mode=1777 --network host \
    -v "${app_dir}:/usr/src" \
    -v "${cache_dir}:/opt/sonar-cache" \
    -e SONAR_HOST_URL="${SONAR_URL}" -e SONAR_TOKEN="${SONAR_TOKEN}" \
    -e SONAR_USER_HOME=/opt/sonar-cache \
    sonarsource/sonar-scanner-cli:11 \
    -Dsonar.projectKey="${pkey}" \
    -Dsonar.projectName="${pkey}" \
    -Dsonar.working.directory=/tmp/.scannerwork \
    -Dsonar.qualitygate.wait=true \
    -Dsonar.qualitygate.timeout=180 \
    "$@"
}

# Scan without aborting the run when the Quality Gate fails (baseline / informational scans).
# Soft success (0) is returned only for a genuine Quality Gate failure, i.e. when the scanner output
# carries the gate failure marker. Any other non-zero exit (auth, network, Docker, Maven, validation)
# is printed in full and re-raised, so `set -e` aborts instead of silently recording a "pass".
run_scan_soft() {
  local rc=0 log
  log="$(mktemp "${TMPDIR:-/tmp}/sonar-scan-XXXXXX.log")"
  run_scan "$@" >"$log" 2>&1 || rc=$?
  if [[ $rc -eq 0 ]]; then
    rm -f "$log"
    return 0
  fi
  if grep -q 'QUALITY GATE STATUS: FAILED' "$log"; then
    grep -E 'QUALITY GATE STATUS' "$log" | sed 's/^/  /' || true
    echo "  (quality gate failed - continuing, see summary)"
    rm -f "$log"
    return 0
  fi
  echo "  (scanner error - aborting)"
  cat "$log"
  rm -f "$log"
  return "$rc"
}

ensure_strict_qg

if [[ -z "$WORKDIR" ]]; then
  WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/sonarqube-git-poc-XXXXXX")"
  OWN_WORKDIR=1
elif [[ -n "$(ls -A "$WORKDIR" 2>/dev/null)" ]]; then
  echo "WORKDIR ${WORKDIR} is not empty; point it at a new empty directory" >&2
  exit 1
fi
mkdir -p "$WORKDIR"

echo ""
echo "=================================================================="
echo "Setup isolated Git repo at ${WORKDIR} with 'development' branch"
echo "=================================================================="
cp -a "${ROOT}/apps" "${WORKDIR}/apps"
cd "$WORKDIR"
git init -b development >/dev/null
git config user.name "${POC_GIT_NAME:-POC Runner}"
git config user.email "${POC_GIT_EMAIL:-}"
git add .
git commit -m "chore: initial clean baseline on development" >/dev/null

echo ""
echo "=================================================================="
echo "STEP 1: Baseline scan of 'development' branch (all 4 apps)"
echo "=================================================================="

# Accept the two pre-existing Python findings before scanning (no-op on a fresh deploy, where the
# project does not exist yet) so a re-run keeps its green baseline without manual triage.
LOCAL_PORT="$LOCAL_PORT" "${ROOT}/scripts/triage-baseline.sh"

for app in java-app nestjs-app python-app go-app; do
  run_scan_soft "${WORKDIR}/apps/${app}" "${app}-development"
done

# The first Python scan is what creates the project, so triage again and re-scan it: with the two
# accepted findings already resolved the baseline gate is green from then on, with no manual step.
LOCAL_PORT="$LOCAL_PORT" "${ROOT}/scripts/triage-baseline.sh"
run_scan_soft "${WORKDIR}/apps/python-app" "python-app-development"

for app in java-app nestjs-app python-app go-app; do
  query_project_summary "${app}-development"
done

echo ""
echo "=================================================================="
echo "STEP 2: Test native -Dsonar.branch.name on Free Community Build"
echo "=================================================================="
# Community Build is expected to reject sonar.branch.name. Only that specific refusal is tolerated;
# any other failure (auth, network, Docker) aborts the run with the scanner's exit code.
NATIVE_RC=0
NATIVE_OUT=$(run_scan "${WORKDIR}/apps/python-app" "python-app-development" -Dsonar.branch.name=feature/native-test 2>&1) || NATIVE_RC=$?
echo "Exit code: ${NATIVE_RC}"
NATIVE_REFUSAL='To use the property "sonar.branch.name" and analyze branches, Developer Edition or above is required'
if [[ $NATIVE_RC -eq 0 ]] || ! grep -qF "$NATIVE_REFUSAL" <<<"$NATIVE_OUT"; then
  echo "  (expected a non-zero scanner exit with the Community Build refusal:"
  echo "   ${NATIVE_REFUSAL}"
  echo "   got exit ${NATIVE_RC} without it - aborting)"
  echo "$NATIVE_OUT"
  exit "$(( NATIVE_RC == 0 ? 1 : NATIVE_RC ))"
fi
echo "$NATIVE_OUT" | grep -i -E "ERROR|branch|edition|upgrade|commercial" | head -n 10 || echo "$NATIVE_OUT" | tail -n 10

echo ""
echo "=================================================================="
echo "STEP 3: Free Multi-Branch Workaround (projectKey per branch)"
echo "  Creating feature branches with intentional bugs/security flaws"
echo "=================================================================="

# --- Branch 1: feature/python-security ---
git checkout -b feature/python-security development >/dev/null
cat > "${WORKDIR}/apps/python-app/app.py" <<'EOF'
import hashlib
import os
import subprocess
from flask import Flask, jsonify, request

app = Flask(__name__)
DB_PASSWORD = "hardcoded-dev-password-12345"


@app.get("/health")
def health():
    return jsonify({"service": "python-app", "status": "ok"})


@app.get("/")
def index():
    item = request.args.get("item", "default")
    digest = hashlib.md5(item.encode()).hexdigest()
    cmd = f"echo {item}"
    output = subprocess.check_output(cmd, shell=True, text=True)
    return jsonify({"service": "python-app", "digest": digest, "out": output, "pw_len": len(DB_PASSWORD)})
EOF
git add apps/python-app/app.py
git commit -m "feat(python): introduce insecure md5, hardcoded secret, and shell=True" >/dev/null

echo "--- Scanning feature/python-security (expect FAIL) ---"
run_scan_soft "${WORKDIR}/apps/python-app" "python-app-feature-python-security"
query_project_summary "python-app-feature-python-security"

# --- Branch 2: feature/java-security ---
git checkout -b feature/java-security development >/dev/null
cat > "${WORKDIR}/apps/java-app/src/main/java/com/sonarqube/poc/App.java" <<'EOF'
package com.sonarqube.poc;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.Statement;
import java.util.concurrent.Executors;

public class App {
  private static final int DEFAULT_PORT = 8080;
  private static final String HARDCODED_PASS = "SuperSecretJavaPass123!";

  public static String buildHealthResponse() {
    return "{\"service\":\"java-app\",\"status\":\"ok\"}";
  }

  public static String unsafeLookup(String user) throws Exception {
    MessageDigest md = MessageDigest.getInstance("MD5");
    byte[] hash = md.digest(user.getBytes(StandardCharsets.UTF_8));
    try (Connection conn = DriverManager.getConnection("jdbc:h2:mem:test", "sa", HARDCODED_PASS);
         Statement stmt = conn.createStatement()) {
      stmt.executeQuery("SELECT * FROM users WHERE name = '" + user + "'");
    }
    return String.valueOf(hash.length);
  }

  public static String greet(String name) {
    if (name == null) {
      return "{\"service\":\"java-app\",\"greeting\":\"hello " + name.toLowerCase() + "\"}";
    }
    return "{\"service\":\"java-app\",\"greeting\":\"hello " + name + "\"}";
  }

  public static void main(String[] args) throws IOException {
    int port = Integer.parseInt(System.getenv().getOrDefault("PORT", String.valueOf(DEFAULT_PORT)));
    HttpServer server = HttpServer.create(new InetSocketAddress(port), 0);
    server.createContext("/health", exchange -> sendJson(exchange, 200, buildHealthResponse()));
    server.createContext("/", exchange -> sendJson(exchange, 200, greet("world")));
    server.setExecutor(Executors.newVirtualThreadPerTaskExecutor());
    server.start();
  }

  private static void sendJson(HttpExchange exchange, int status, String body) throws IOException {
    byte[] bytes = body.getBytes(StandardCharsets.UTF_8);
    exchange.getResponseHeaders().set("Content-Type", "application/json");
    exchange.sendResponseHeaders(status, bytes.length);
    try (OutputStream os = exchange.getResponseBody()) {
      os.write(bytes);
    }
  }
}
EOF
git add apps/java-app/src/main/java/com/sonarqube/poc/App.java
git commit -m "feat(java): introduce SQLi, MD5, hardcoded password, NPE bug" >/dev/null

echo "--- Scanning feature/java-security (expect FAIL) ---"
run_scan_soft "${WORKDIR}/apps/java-app" "java-app-feature-java-security"
query_project_summary "java-app-feature-java-security"

# --- Branch 3: feature/nestjs-security ---
git checkout -b feature/nestjs-security development >/dev/null
cat > "${WORKDIR}/apps/nestjs-app/src/app.service.ts" <<'EOF'
import { Injectable } from '@nestjs/common';
import { exec } from 'child_process';

@Injectable()
export class AppService {
  getHealth(): { service: string; status: string } {
    return { service: 'nestjs-app', status: 'ok' };
  }

  getItems(filter?: string): { service: string; items: string[] } {
    const apiSecret = 'FAKE_API_KEY_FOR_POC';
    if (filter) {
      exec('echo ' + filter);
    }
    if (apiSecret == apiSecret) {
      return { service: 'nestjs-app', items: ['widget-a', 'widget-b'] };
    }
    return { service: 'nestjs-app', items: [] };
  }
}
EOF
git add apps/nestjs-app/src/app.service.ts
git commit -m "feat(nestjs): introduce command injection and identical expression bug" >/dev/null

echo "--- Scanning feature/nestjs-security (expect FAIL) ---"
run_scan_soft "${WORKDIR}/apps/nestjs-app" "nestjs-app-feature-nestjs-security"
query_project_summary "nestjs-app-feature-nestjs-security"

# --- Branch 4: feature/go-security ---
git checkout -b feature/go-security development >/dev/null
cat > "${WORKDIR}/apps/go-app/main.go" <<'EOF'
package main

import (
	"crypto/md5"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/exec"
	"time"
)

type healthResponse struct {
	Service string `json:"service"`
	Status  string `json:"status"`
}

func healthHandler(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, healthResponse{Service: "go-app", Status: "ok"})
}

func usersHandler(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query().Get("q")
	sum := md5.Sum([]byte(q))
	_ = exec.Command("sh", "-c", "echo "+q).Run()
	writeJSON(w, http.StatusOK, map[string]string{"hash": fmt.Sprintf("%x", sum)})
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func newMux() *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("/health", healthHandler)
	mux.HandleFunc("/", usersHandler)
	return mux
}

func main() {
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	srv := &http.Server{Addr: ":" + port, Handler: newMux(), ReadHeaderTimeout: 5 * time.Second}
	log.Fatal(srv.ListenAndServe())
}
EOF
git add apps/go-app/main.go
git commit -m "feat(go): introduce weak md5 and shell command injection" >/dev/null

echo "--- Scanning feature/go-security (expect FAIL) ---"
run_scan_soft "${WORKDIR}/apps/go-app" "go-app-feature-go-security"
query_project_summary "go-app-feature-go-security"

echo ""
echo "=================================================================="
echo "Verify 'development' branch stayed CLEAN & ISOLATED while features failed"
echo "=================================================================="
for app in java-app nestjs-app python-app go-app; do
  query_project_summary "${app}-development"
done

echo ""
echo "=================================================================="
echo "STEP 4: Fix issues on all 4 feature branches, re-scan, then merge to development"
echo "=================================================================="

git checkout feature/python-security >/dev/null
cat > "${WORKDIR}/apps/python-app/app.py" <<'EOF'
import hashlib
import os
from flask import Flask, jsonify, request

app = Flask(__name__)


@app.get("/health")
def health():
    return jsonify({"service": "python-app", "status": "ok"})


@app.get("/")
def index():
    item = request.args.get("item", "default")
    safe_item = "".join(ch for ch in item if ch.isalnum() or ch in ("-", "_")) or "default"
    digest = hashlib.sha256(safe_item.encode("utf-8")).hexdigest()
    return jsonify({"service": "python-app", "item": safe_item, "digest": digest})


if __name__ == "__main__":
    port = int(os.environ.get("PORT", "5000"))
    app.run(host="0.0.0.0", port=port)
EOF
git add apps/python-app/app.py
git commit -m "fix(python): replace md5/shell=True/hardcoded secret with sha256 & sanitized input" >/dev/null
run_scan_soft "${WORKDIR}/apps/python-app" "python-app-feature-python-security"
query_project_summary "python-app-feature-python-security"

git checkout feature/java-security >/dev/null
cp "${ROOT}/apps/java-app/src/main/java/com/sonarqube/poc/App.java" "${WORKDIR}/apps/java-app/src/main/java/com/sonarqube/poc/App.java"
git add apps/java-app/src/main/java/com/sonarqube/poc/App.java
git commit -m "fix(java): remove SQLi, MD5, hardcoded secret, and NPE" >/dev/null
run_scan_soft "${WORKDIR}/apps/java-app" "java-app-feature-java-security"
query_project_summary "java-app-feature-java-security"

git checkout feature/nestjs-security >/dev/null
cp "${ROOT}/apps/nestjs-app/src/app.service.ts" "${WORKDIR}/apps/nestjs-app/src/app.service.ts"
git add apps/nestjs-app/src/app.service.ts
git commit -m "fix(nestjs): remove command injection, hardcoded key, and tautology" >/dev/null
run_scan_soft "${WORKDIR}/apps/nestjs-app" "nestjs-app-feature-nestjs-security"
query_project_summary "nestjs-app-feature-nestjs-security"

git checkout feature/go-security >/dev/null
cp "${ROOT}/apps/go-app/main.go" "${WORKDIR}/apps/go-app/main.go"
git add apps/go-app/main.go
git commit -m "fix(go): remove weak md5 and shell exec" >/dev/null
run_scan_soft "${WORKDIR}/apps/go-app" "go-app-feature-go-security"
query_project_summary "go-app-feature-go-security"

echo ""
echo "=================================================================="
echo "STEP 5: Merge fixed feature branches into 'development' & re-scan development"
echo "=================================================================="
git checkout development >/dev/null
for br in feature/python-security feature/java-security feature/nestjs-security feature/go-security; do
  git merge --no-ff -m "Merge ${br} into development" "$br" >/dev/null
done

for app in java-app nestjs-app python-app go-app; do
  run_scan_soft "${WORKDIR}/apps/${app}" "${app}-development"
  query_project_summary "${app}-development"
done

echo ""
echo "=================================================================="
echo "STEP 6: Pitfall proof - sharing one projectKey overwrites development"
echo "=================================================================="
run_scan_soft "${WORKDIR}/apps/python-app" "python-app-shared-pitfall"
echo "Shared key after scanning clean development:"
query_project_summary "python-app-shared-pitfall"
git checkout -b feature/overwrite-pitfall development >/dev/null
cat > "${WORKDIR}/apps/python-app/app.py" <<'EOF'
import subprocess
from flask import Flask, request

app = Flask(__name__)

@app.get("/")
def index():
    return subprocess.check_output("echo " + request.args.get("x", "a"), shell=True, text=True)
EOF
run_scan_soft "${WORKDIR}/apps/python-app" "python-app-shared-pitfall" 2>&1
echo "Shared key after scanning dirty feature branch:"
query_project_summary "python-app-shared-pitfall"
git checkout development >/dev/null
echo "Notice how a single shared projectKey has NO branch separation: dirty feature scans overwrite main/development status."

echo ""
echo "POC Branch Workflow Complete!"
