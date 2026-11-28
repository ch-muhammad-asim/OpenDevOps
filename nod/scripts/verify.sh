#!/usr/bin/env bash
# verify.sh — end-to-end checks for the nod + Traefik + OpenCode bridge stack. Read-only; prints PASS/FAIL.
#
#   sudo bash /opt/nod/scripts/verify.sh [https://nod.example.com]
#
# Exit code is non-zero when any check fails. Secrets are never printed.
set -uo pipefail

STACK_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SELF_HOST="$STACK_DIR/nod/deployment/self-host"
ENV_FILE="$SELF_HOST/.env"
PUBLIC_URL=${1:-$(sed -n 's/^NOD_PUBLIC_URL=//p' "$ENV_FILE" | tail -1)}
HOST=${PUBLIC_URL#*://}; HOST=${HOST%%/*}
fails=0

pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; fails=$((fails + 1)); }
envval() { sed -n "s/^$1=//p" "$ENV_FILE" | tail -1; }
compose_exec() {
  docker compose -f "$SELF_HOST/compose.yaml" -f "$SELF_HOST/compose.override.yaml" \
    --env-file "$ENV_FILE" exec -T "$1" "${@:2}" 2>/dev/null
}

echo "== containers"
docker compose -f "$SELF_HOST/compose.yaml" -f "$SELF_HOST/compose.override.yaml" \
  --env-file "$ENV_FILE" ps --format 'table {{.Service}}\t{{.Status}}'
if [ "$(docker ps --filter health=unhealthy --format '{{.Names}}' | wc -l)" -eq 0 ]; then
  pass "no unhealthy containers"
else
  fail "unhealthy containers: $(docker ps --filter health=unhealthy --format '{{.Names}}' | tr '\n' ' ')"
fi

echo
echo "== public host listeners (expect 22, 80, 443, 31297 only)"
ss -tlnH | awk '$4 !~ /^(127\.|\[::1\])/ {print $4}' | sed 's/.*://' | sort -un | tr '\n' ' '
echo
extra=$(ss -tlnH | awk '$4 !~ /^(127\.|\[::1\])/ {print $4}' | sed 's/.*://' | sort -un | grep -Ev '^(22|80|443|31297)$' || true)
if [ -z "$extra" ]; then
  pass "only 22/80/443/31297 listening publicly"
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
echo "== edge firewall: Cloudflare-only"
if iptables -S NOD-EDGE 2>/dev/null | grep -q -- '-j DROP'; then
  pass "NOD-EDGE drops non-Cloudflare 80/443"
else
  fail "NOD-EDGE rule missing"
fi
if iptables -S DOCKER-USER 2>/dev/null | grep -q '169.254.169.254'; then
  pass "IMDS reject present in DOCKER-USER"
else
  fail "IMDS reject missing"
fi

echo
echo "== cloud metadata blocked from a container"
if docker run --rm --network nod-server_outbound alpine:3.22 \
  sh -c 'wget -T 3 -qO- http://169.254.169.254/latest/meta-data/ 2>/dev/null' >/dev/null 2>&1; then
  fail "a container reached 169.254.169.254"
else
  pass "169.254.169.254 unreachable from a container"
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
answer=$(compose_exec server node -e 'fetch("http://opencode-bridge:18387/v1/chat/completions",{method:"POST",headers:{Authorization:"Bearer "+process.env.OPENAI_COMPATIBLE_API_KEY,"Content-Type":"application/json"},body:JSON.stringify({model:"opencode/deepseek-v4.1-flash-free",messages:[{role:"user",content:"Reply with the single word: bridge-ok"}]})}).then(r=>r.text()).then(t=>process.stdout.write(t))')
if printf '%s' "$answer" | grep -q '"content"'; then
  pass "bridge answered: $(printf '%s' "$answer" | grep -o '"content":"[^"]*"' | head -1 | cut -c1-80)"
else
  fail "bridge chat completion failed: $(printf '%s' "$answer" | cut -c1-160)"
fi

echo
echo "== public URL through Cloudflare"
headers=$(curl -sI -m 20 "$PUBLIC_URL/")
code=$(printf '%s' "$headers" | head -1 | awk '{print $2}')
if [ "$code" = 200 ] || [ "$code" = 302 ]; then
  pass "$PUBLIC_URL/ -> $code"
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
health=$(curl -s -o /dev/null -w '%{http_code}' -m 20 -H "Authorization: Bearer $(envval NOD_AUTH_TOKEN)" "$PUBLIC_URL/api/health")
if [ "$health" = 200 ]; then
  pass "/api/health -> 200"
else
  fail "/api/health -> $health"
fi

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

echo
if [ "$fails" -eq 0 ]; then echo "ALL CHECKS PASSED"; else echo "$fails CHECK(S) FAILED"; fi
[ "$fails" -eq 0 ]
