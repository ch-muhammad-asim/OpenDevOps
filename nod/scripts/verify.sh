#!/usr/bin/env bash
# verify.sh — end-to-end checks for the nod + Traefik + OpenCode bridge stack. Prints PASS/FAIL/SKIP.
#
#   sudo bash /opt/nod/scripts/verify.sh [--skip-chat] [https://nod.example.com]
#
# Note: NOT strictly read-only — it runs a temporary alpine:3.22 container on nod-server_outbound
# to test egress + IMDS blocking, and (unless --skip-chat is passed) posts one test chat message.
# Exit code is non-zero when any check fails. Secrets are never printed.
set -uo pipefail

STACK_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SELF_HOST="$STACK_DIR/nod/deployment/self-host"
ENV_FILE="$SELF_HOST/.env"
SKIP_CHAT=0
PUBLIC_URL=""

for arg in "$@"; do
  case "$arg" in
    --skip-chat) SKIP_CHAT=1 ;;
    -h|--help)
      echo "Usage: sudo bash $0 [--skip-chat] [https://nod.example.com]"
      exit 0
      ;;
    *) PUBLIC_URL=$arg ;;
  esac
done

[ -n "$PUBLIC_URL" ] || PUBLIC_URL=$(sed -n 's/^NOD_PUBLIC_URL=//p' "$ENV_FILE" | tail -1)
HOST=${PUBLIC_URL#*://}; HOST=${HOST%%/*}
fails=0
passes=0
skips=0

pass() { printf 'PASS  %s\n' "$*"; passes=$((passes + 1)); }
fail() { printf 'FAIL  %s\n' "$*"; fails=$((fails + 1)); }
skip() { printf 'SKIP  %s\n' "$*"; skips=$((skips + 1)); }
envval() { sed -n "s/^$1=//p" "$ENV_FILE" | tail -1; }
COMPOSE=(docker compose -f "$SELF_HOST/compose.yaml" -f "$SELF_HOST/compose.override.yaml" --env-file "$ENV_FILE")
compose_exec() {
  "${COMPOSE[@]}" exec -T "$1" "${@:2}" 2>/dev/null
}

echo "== containers"
"${COMPOSE[@]}" ps --format 'table {{.Service}}\t{{.Status}}'
expected_services=$("${COMPOSE[@]}" config --services | sort)
running_services=$("${COMPOSE[@]}" ps --status running --services | sort)
missing_services=$(comm -23 <(printf '%s\n' "$expected_services") <(printf '%s\n' "$running_services"))
if [ -n "$expected_services" ] && [ -z "$missing_services" ]; then
  pass "all expected services running ($(printf '%s\n' "$expected_services" | wc -l))"
else
  fail "missing or stopped services: $(printf '%s' "$missing_services" | tr '\n' ' ')"
fi
if [ "$(docker ps --filter health=unhealthy --format '{{.Names}}' | wc -l)" -eq 0 ]; then
  pass "no unhealthy containers"
else
  fail "unhealthy containers: $(docker ps --filter health=unhealthy --format '{{.Names}}' | tr '\n' ' ')"
fi

echo
EXTRA_PORTS=$(envval NOD_EXTRA_TCP_PORTS)
allowed_regex='^(22|80|443'
for p in ${EXTRA_PORTS//,/ }; do
  [ -n "$p" ] || continue
  allowed_regex="${allowed_regex}|${p}"
done
allowed_regex="${allowed_regex})$"
echo "== public host listeners (expect 22, 80, 443${EXTRA_PORTS:+, $EXTRA_PORTS} only)"
ss -tlnH | awk '$4 !~ /^(127\.|\[::1\])/ {print $4}' | sed 's/.*://' | sort -un | tr '\n' ' '
echo
extra=$(ss -tlnH | awk '$4 !~ /^(127\.|\[::1\])/ {print $4}' | sed 's/.*://' | sort -un | grep -Ev "$allowed_regex" || true)
if [ -z "$extra" ]; then
  pass "only expected public ports listening"
else
  fail "unexpected public listeners: $extra"
fi

echo
echo "== nod has no host port (Traefik only)"
if ss -tlnH | awk '{print $4}' | grep -q ':4310$'; then
  fail "4310 is published on the host"
else
  pass "4310 not published"
fi

echo
echo "== edge firewall: Cloudflare-only + IMDS reject"
if iptables -C DOCKER-USER -j NOD-EDGE 2>/dev/null; then
  pass "DOCKER-USER jumps to NOD-EDGE"
else
  fail "DOCKER-USER jump to NOD-EDGE missing"
fi
if iptables -S NOD-EDGE 2>/dev/null | grep -q -- '-j DROP'; then
  pass "NOD-EDGE drops non-Cloudflare 80/443"
else
  fail "NOD-EDGE DROP rule missing"
fi
expected_cf4=$(grep -c '[^[:space:]]' /etc/nod/cloudflare-ips-v4 2>/dev/null || echo 0)
actual_cf4=$(iptables -S NOD-EDGE 2>/dev/null | grep -c -- '-j ACCEPT' || echo 0)
if [ "$expected_cf4" -gt 0 ] && [ "$actual_cf4" -eq "$expected_cf4" ]; then
  pass "NOD-EDGE ACCEPT count matches Cloudflare IPv4 ranges ($actual_cf4/$expected_cf4)"
else
  fail "NOD-EDGE ACCEPT count mismatch ($actual_cf4 vs $expected_cf4 ranges)"
fi
if iptables -S DOCKER-USER 2>/dev/null | grep -q '169.254.169.254'; then
  pass "IMDS reject present in DOCKER-USER"
else
  fail "IMDS reject missing"
fi

echo
echo "== cloud metadata blocked from a container (with positive egress control)"
imds_out=$(docker run --rm --network nod-server_outbound alpine:3.22 sh -c '
  if nc -z -w 3 1.1.1.1 443 >/dev/null 2>&1; then
    echo "CTRL_OK"
  else
    echo "CTRL_FAIL"
  fi
  if wget -T 3 -qO- http://169.254.169.254/latest/meta-data/ >/dev/null 2>&1; then
    echo "IMDS_REACHABLE"
  else
    echo "IMDS_BLOCKED"
  fi
' 2>/dev/null || echo "DOCKER_ERR")
if printf '%s\n' "$imds_out" | grep -qx 'CTRL_OK' && printf '%s\n' "$imds_out" | grep -qx 'IMDS_BLOCKED'; then
  pass "169.254.169.254 unreachable while 1.1.1.1:443 is reachable from same container"
else
  fail "IMDS / positive-control check failed: $(printf '%s' "$imds_out" | tr '\n' ' ')"
fi

echo
echo "== bridge /v1/models (from nod's own container)"
models=$(compose_exec server node -e 'fetch("http://opencode-bridge:18387/v1/models",{headers:{Authorization:"Bearer "+process.env.OPENAI_COMPATIBLE_API_KEY}}).then(r=>r.text()).then(t=>process.stdout.write(t))')
count=$(printf '%s' "$models" | grep -o '"id"' | grep -c '^"id"$' || true)
if [ "$count" -gt 0 ]; then
  pass "bridge lists $count models"
  printf '%s' "$models" | grep -o '"id":"[^"]*"' | head -5
else
  fail "bridge /v1/models returned nothing"
fi

echo
echo "== bridge chat completion (free model)"
if [ "$SKIP_CHAT" -eq 1 ]; then
  skip "bridge chat completion skipped (--skip-chat)"
else
  answer=$(compose_exec server node -e 'fetch("http://opencode-bridge:18387/v1/chat/completions",{method:"POST",headers:{Authorization:"Bearer "+process.env.OPENAI_COMPATIBLE_API_KEY,"Content-Type":"application/json"},body:JSON.stringify({model:"opencode/deepseek-v4.1-flash-free",messages:[{role:"user",content:"Reply with the single word: bridge-ok"}]})}).then(r=>r.text()).then(t=>process.stdout.write(t))')
  if printf '%s' "$answer" | grep -q '"content"'; then
    pass "bridge answered: $(printf '%s' "$answer" | grep -o '"content":"[^"]*"' | head -1 | cut -c1-80)"
  else
    fail "bridge chat completion failed: $(printf '%s' "$answer" | cut -c1-160)"
  fi
fi

echo
echo "== public URL through Cloudflare"
headers=$(curl -sI -m 20 "$PUBLIC_URL/")
code=$(printf '%s' "$headers" | head -1 | awk '{print $2}')
cf_challenged=0
if [ "$code" = 200 ] || [ "$code" = 302 ]; then
  pass "$PUBLIC_URL/ -> $code"
elif [ "$code" = 403 ] && printf '%s' "$headers" | grep -qi '^cf-mitigated:'; then
  cf_challenged=1
  skip "$PUBLIC_URL/ -> 403 (Cloudflare bot challenge from datacenter IP; verify from a workstation)"
else
  fail "$PUBLIC_URL/ -> $code"
fi
if printf '%s' "$headers" | grep -qi '^cf-ray:'; then
  pass "response carries a Cloudflare cf-ray header"
else
  fail "no cf-ray header: the request did not come through Cloudflare"
fi
if printf '%s' "$headers" | grep -qi '^server: cloudflare'; then
  pass "Cloudflare is the edge"
else
  fail "edge server header missing"
fi

echo
echo "== public TLS certificate (Cloudflare edge)"
if openssl s_client -servername "$HOST" -connect "$HOST:443" -verify_return_error </dev/null >/dev/null 2>&1; then
  pass "valid TLS certificate presented for $HOST"
else
  fail "TLS certificate verification failed for $HOST"
fi

echo
echo "== nod API health + a real chat through nod (token auth)"
if [ "$cf_challenged" -eq 1 ]; then
  skip "/api/health skipped (Cloudflare challenged this origin IP; verify from a workstation)"
else
  health=$(curl -s -o /dev/null -w '%{http_code}' -m 20 -H "Authorization: Bearer $(envval NOD_AUTH_TOKEN)" "$PUBLIC_URL/api/health")
  if [ "$health" = 200 ]; then
    pass "/api/health -> 200"
  else
    fail "/api/health -> $health"
  fi
fi

if [ "$SKIP_CHAT" -eq 1 ]; then
  skip "nod chat test skipped (--skip-chat)"
elif [ "$cf_challenged" -eq 1 ]; then
  skip "nod chat test skipped (Cloudflare challenged this origin IP; verify from a workstation)"
else
  TOKEN=$(envval NOD_AUTH_TOKEN)
  t0=$(date -u +%FT%TZ)
  curl -s -o /dev/null -m 30 -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -d '{"text":"In one short sentence, say which model answers you."}' "$PUBLIC_URL/api/messages"
  answer_text=""
  for _ in $(seq 1 36); do
    sleep 5
    answer_text=$(curl -s -m 20 -H "Authorization: Bearer $TOKEN" "$PUBLIC_URL/api/messages" |
      jq -r --arg t "$t0" '[.messages[] | select(.role=="assistant" and .createdAt > $t)] | last | .text // empty' 2>/dev/null)
    [ -n "$answer_text" ] && break
  done
  if [ -n "$answer_text" ]; then
    pass "nod answered via the bridge: $(printf '%s' "$answer_text" | tr '\n' ' ' | cut -c1-120)"
  else
    fail "no assistant message within 3 minutes"
  fi
fi

echo
if [ "$fails" -eq 0 ]; then
  echo "ALL CHECKS PASSED ($passes passed, $skips skipped)"
else
  echo "$fails CHECK(S) FAILED ($passes passed, $skips skipped)"
fi
[ "$fails" -eq 0 ]
