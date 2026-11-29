#!/usr/bin/env bash
# Smoke-test the public OpenAI-compatible endpoint behind the Cloudflare Tunnel:
#   1. Confirm a request WITHOUT the API key returns HTTP 401.
#   2. Query GET /v1/models WITH the API key (read from a file, never printed).
#   3. Send one benign chat completion WITH the API key and print the reply.
#
# Env vars:
#   LLM_HOSTNAME   Public hostname (e.g. llm.example.com); falls back to $SECRETS_DIR/hostname
#   API_KEY_FILE   Path to API key file (default: $SECRETS_DIR/api-key)
#   SECRETS_DIR    Secrets folder (default: $HOME/.config/kaggle-llm)
#   MODEL_ID       Model alias to request (default: deepseek-r1-32b-abliterated)
#   MAX_TOKENS     Token budget for the chat test (default: 2048)
#   CHAT_TIMEOUT   Curl timeout in seconds for the chat test (default: max(300, MAX_TOKENS / 5 + 120))

set -euo pipefail

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Error: required command '$1' is not installed." >&2
    exit 1
  }
}

require_cmd curl
require_cmd jq

SECRETS_DIR="${SECRETS_DIR:-$HOME/.config/kaggle-llm}"
API_KEY_FILE="${API_KEY_FILE:-${SECRETS_DIR}/api-key}"
MODEL_ID="${MODEL_ID:-deepseek-r1-32b-abliterated}"
MAX_TOKENS="${MAX_TOKENS:-2048}"
default_chat_timeout=$(( MAX_TOKENS / 5 + 120 ))
if (( default_chat_timeout < 300 )); then
  default_chat_timeout=300
fi
CHAT_TIMEOUT="${CHAT_TIMEOUT:-$default_chat_timeout}"

if [[ -z "${LLM_HOSTNAME:-}" && -r "${SECRETS_DIR}/hostname" ]]; then
  LLM_HOSTNAME="$(tr -d '\r\n' < "${SECRETS_DIR}/hostname")"
fi
: "${LLM_HOSTNAME:?Set LLM_HOSTNAME (e.g. llm.example.com) or run create-tunnel.sh first}"

if [[ ! -r "$API_KEY_FILE" ]]; then
  echo "Error: API_KEY_FILE '$API_KEY_FILE' is not readable." >&2
  exit 1
fi
API_KEY="$(tr -d '\r\n' < "$API_KEY_FILE")"
if [[ -z "$API_KEY" ]]; then
  echo "Error: API_KEY_FILE '$API_KEY_FILE' is empty." >&2
  exit 1
fi

BASE_URL="https://${LLM_HOSTNAME}/v1"

echo "1) Checking unauthenticated request is rejected with HTTP 401..."
unauth_code="$(curl -sS -o /dev/null -w '%{http_code}' \
  -X POST "${BASE_URL}/chat/completions" \
  -H "Content-Type: application/json" \
  --data "$(jq -nc --arg model "$MODEL_ID" '{model:$model,messages:[{role:"user",content:"ping"}],max_tokens:8}')")"

if [[ "$unauth_code" != "401" ]]; then
  echo "FAIL: expected HTTP 401 without API key, got HTTP ${unauth_code}" >&2
  exit 1
fi
echo "   PASS: unauthenticated request returned HTTP 401."

echo "2) Checking GET ${BASE_URL}/models with Bearer API key..."
models_resp="$(curl -fsS \
  --config <(printf 'header = "Authorization: Bearer %s"\n' "$API_KEY") \
  "${BASE_URL}/models")"
echo "   Models:"
jq -r '.data[]?.id | "   - \(.)"' <<< "$models_resp"

echo "3) Sending test chat completion to ${BASE_URL}/chat/completions ..."
chat_payload="$(jq -nc \
  --arg model "$MODEL_ID" \
  --argjson max_tokens "$MAX_TOKENS" \
  '{
    model: $model,
    messages: [{role: "user", content: "Explain the TCP three-way handshake in 5 bullet points."}],
    max_tokens: $max_tokens,
    temperature: 0.6
  }')"

chat_resp="$(curl -fsS --max-time "$CHAT_TIMEOUT" \
  -X POST "${BASE_URL}/chat/completions" \
  --config <(printf 'header = "Authorization: Bearer %s"\n' "$API_KEY") \
  -H "Content-Type: application/json" \
  --data "$chat_payload")"

echo
echo "=== Response ==="
content="$(jq -r '.choices[0].message.content | select(. != null and . != "")' <<< "$chat_resp")"
reasoning="$(jq -r '.choices[0].message.reasoning_content | select(. != null and . != "")' <<< "$chat_resp")"
finish_reason="$(jq -r '.choices[0].finish_reason // ""' <<< "$chat_resp")"
if [[ -n "$content" ]]; then
  printf '%s\n' "$content"
elif [[ -n "$reasoning" && "$finish_reason" == "length" ]]; then
  echo "(no final answer: the model used all MAX_TOKENS on reasoning; raise MAX_TOKENS)"
  echo "Reasoning (truncated):"
  printf '%s\n' "${reasoning:0:400}"
elif [[ -n "$reasoning" ]]; then
  echo "(no final answer; reasoning only)"
  echo "Reasoning (truncated):"
  printf '%s\n' "${reasoning:0:400}"
else
  echo "FAIL: empty answer and no reasoning" >&2
  exit 1
fi
echo
echo "=== Usage ==="
jq -r '
  "completion_tokens=" + ((.usage.completion_tokens // 0) | tostring) +
  ", predicted_per_second=" + ((.timings.predicted_per_second // "n/a") | tostring)
' <<< "$chat_resp"
if [[ "$finish_reason" == "length" ]]; then
  echo "WARNING: reply hit MAX_TOKENS"
fi
echo "All endpoint checks passed."
