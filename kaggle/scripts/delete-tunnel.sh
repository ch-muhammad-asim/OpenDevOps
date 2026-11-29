#!/usr/bin/env bash
# Delete the Cloudflare proxied CNAME record and named tunnel created by
# create-tunnel.sh, and remove local tunnel metadata files.
#
# Required env vars:
#   CF_ACCOUNT_ID     Cloudflare Account ID
#   CF_ZONE           Root DNS zone (e.g. example.com)
#   LLM_HOSTNAME      Public hostname to remove (e.g. llm.example.com)
#   CF_API_TOKEN_FILE Path to file containing a Cloudflare API token
#                     (or CF_API_TOKEN env var; token is never echoed)
#
# Optional env vars:
#   TUNNEL_NAME       Tunnel name (default: kaggle-llm)
#   SECRETS_DIR       Local secrets folder (default: $HOME/.config/kaggle-llm)

set -euo pipefail

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Error: required command '$1' is not installed." >&2
    exit 1
  }
}

require_cmd curl
require_cmd jq

: "${CF_ACCOUNT_ID:?Set CF_ACCOUNT_ID to your Cloudflare Account ID}"
: "${CF_ZONE:?Set CF_ZONE to your Cloudflare zone name (e.g. example.com)}"
: "${LLM_HOSTNAME:?Set LLM_HOSTNAME to your public hostname (e.g. llm.example.com)}"

TUNNEL_NAME="${TUNNEL_NAME:-kaggle-llm}"
SECRETS_DIR="${SECRETS_DIR:-$HOME/.config/kaggle-llm}"

if [[ -n "${CF_API_TOKEN_FILE:-}" ]]; then
  if [[ ! -r "$CF_API_TOKEN_FILE" ]]; then
    echo "Error: CF_API_TOKEN_FILE '$CF_API_TOKEN_FILE' is not readable." >&2
    exit 1
  fi
  CF_API_TOKEN="$(tr -d '\r\n' < "$CF_API_TOKEN_FILE")"
fi

if [[ -z "${CF_API_TOKEN:-}" ]]; then
  echo "Error: provide a Cloudflare API token via CF_API_TOKEN_FILE or CF_API_TOKEN." >&2
  exit 1
fi

cf_api() {
  local method="$1"
  local path="$2"
  local url="https://api.cloudflare.com/client/v4${path}"
  local resp=""
  local curl_rc=0

  resp="$(curl --fail-with-body -sS -X "$method" \
    --config <(printf 'header = "Authorization: Bearer %s"\n' "$CF_API_TOKEN") \
    -H "Content-Type: application/json" \
    "$url")" || curl_rc=$?

  if [[ "$curl_rc" -ne 0 ]] || [[ "$(jq -r '.success // empty' <<< "$resp" 2>/dev/null)" != "true" ]]; then
    echo "Cloudflare API error on ${method} ${path} (curl exit ${curl_rc}):" >&2
    if jq -e '.errors | length > 0' >/dev/null 2>&1 <<< "$resp"; then
      jq -r '.errors[]? | "  [\(.code)] \(.message)"' <<< "$resp" >&2
    elif [[ -n "$resp" ]]; then
      echo "  ${resp}" >&2
    fi
    exit 1
  fi

  printf '%s' "$resp"
}

saved_tunnel_id=""
if [[ -r "${SECRETS_DIR}/tunnel-id" ]]; then
  saved_tunnel_id="$(tr -d '\r\n' < "${SECRETS_DIR}/tunnel-id")"
fi

echo "Looking up Cloudflare tunnel '${TUNNEL_NAME}'..."
list_resp="$(cf_api GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel?name=${TUNNEL_NAME}&is_deleted=false")"
tunnel_id="$(jq -r '.result[0].id // empty' <<< "$list_resp")"

if [[ -n "$tunnel_id" ]]; then
  if [[ -z "$saved_tunnel_id" || "$tunnel_id" != "$saved_tunnel_id" ]]; then
    if [[ -z "$saved_tunnel_id" ]]; then
      echo "Error: Cloudflare tunnel '${TUNNEL_NAME}' (id: ${tunnel_id}) exists, but no local '${SECRETS_DIR}/tunnel-id' file was found." >&2
    else
      echo "Error: Cloudflare tunnel '${TUNNEL_NAME}' (id: ${tunnel_id}) does not match saved tunnel-id '${saved_tunnel_id}' in '${SECRETS_DIR}/tunnel-id'." >&2
    fi
    echo "Refusing to modify DNS or disconnect/delete tunnel '${TUNNEL_NAME}'. Delete it manually in Cloudflare if intended." >&2
    exit 1
  fi
  expected_target="${tunnel_id}.cfargotunnel.com"
  echo "Looking up DNS record '${LLM_HOSTNAME}' in zone '${CF_ZONE}'..."
  zone_resp="$(cf_api GET "/zones?name=${CF_ZONE}")"
  zone_id="$(jq -r '.result[0].id // empty' <<< "$zone_resp")"
  if [[ -n "$zone_id" ]]; then
    dns_resp="$(cf_api GET "/zones/${zone_id}/dns_records?type=CNAME&name=${LLM_HOSTNAME}")"
    record_id="$(jq -r '.result[0].id // empty' <<< "$dns_resp")"
    record_target="$(jq -r '.result[0].content // empty' <<< "$dns_resp")"
    if [[ -n "$record_id" ]]; then
      if [[ "${record_target%.}" == "$expected_target" ]]; then
        echo "Deleting CNAME record ${LLM_HOSTNAME} -> ${record_target} ..."
        cf_api DELETE "/zones/${zone_id}/dns_records/${record_id}" >/dev/null
      else
        echo "Skipping DNS record ${LLM_HOSTNAME}: target '${record_target}' does not match '${expected_target}'." >&2
      fi
    else
      echo "No CNAME record found for ${LLM_HOSTNAME}."
    fi
  else
    echo "Warning: zone '${CF_ZONE}' not found; skipping DNS cleanup." >&2
  fi

  echo "Clearing active connections on tunnel '${TUNNEL_NAME}' (id: ${tunnel_id})..."
  cf_api DELETE "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}/connections" >/dev/null
  echo "Deleting tunnel '${TUNNEL_NAME}' (id: ${tunnel_id})..."
  cf_api DELETE "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}" >/dev/null
  echo "Tunnel '${TUNNEL_NAME}' deleted."
else
  echo "No active tunnel named '${TUNNEL_NAME}' found; skipping tunnel and DNS deletion (if an orphan CNAME for '${LLM_HOSTNAME}' remains, remove it manually)."
fi

if [[ -d "$SECRETS_DIR" ]]; then
  rm -f "${SECRETS_DIR}/tunnel-token" "${SECRETS_DIR}/tunnel-id"
  echo "Removed local tunnel token/id files in ${SECRETS_DIR}."
  echo "To remove all local credentials too: rm -rf '${SECRETS_DIR}'"
fi

echo "Cleanup complete. Remember to stop the Kaggle session and remove LLM_TUNNEL_TOKEN / LLM_API_KEY in Kaggle Secrets if no longer needed."
