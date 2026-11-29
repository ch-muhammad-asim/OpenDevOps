#!/usr/bin/env bash
# Create (or reuse) a remotely managed Cloudflare Named Tunnel, configure its
# ingress to http://127.0.0.1:8080, create/update a proxied CNAME record, and
# save the tunnel token + a random Bearer API key to a 700/600 folder.
#
# Required env vars:
#   CF_ACCOUNT_ID     Cloudflare Account ID
#   CF_ZONE           Root DNS zone (e.g. example.com)
#   LLM_HOSTNAME      Public hostname for the LLM API (e.g. llm.example.com)
#   CF_API_TOKEN_FILE Path to file containing a Cloudflare API token
#                     (or CF_API_TOKEN env var; token is never echoed)
#
# Required Cloudflare API token permissions:
#   - Account -> Cloudflare Tunnel -> Edit
#   - Zone    -> DNS               -> Edit
#
# Optional env vars:
#   TUNNEL_NAME       Tunnel name (default: kaggle-llm)
#   ORIGIN_URL        Origin service URL inside Kaggle (default: http://127.0.0.1:8080)
#   SECRETS_DIR       Output folder for secrets (default: $HOME/.config/kaggle-llm)
#   ROTATE_API_KEY    Set to 1 to regenerate api-key even if it already exists
#   FORCE_REUSE       Set to 1 to take over an existing tunnel whose id is not in $SECRETS_DIR/tunnel-id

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
ORIGIN_URL="${ORIGIN_URL:-http://127.0.0.1:8080}"
SECRETS_DIR="${SECRETS_DIR:-$HOME/.config/kaggle-llm}"
ROTATE_API_KEY="${ROTATE_API_KEY:-0}"
FORCE_REUSE="${FORCE_REUSE:-0}"

# Load Cloudflare API token from file or environment (never echoed)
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
  local data="${3:-}"
  local url="https://api.cloudflare.com/client/v4${path}"
  local resp=""
  local curl_rc=0

  if [[ -n "$data" ]]; then
    resp="$(curl --fail-with-body -sS -X "$method" \
      --config <(printf 'header = "Authorization: Bearer %s"\n' "$CF_API_TOKEN") \
      -H "Content-Type: application/json" \
      --data "$data" \
      "$url")" || curl_rc=$?
  else
    resp="$(curl --fail-with-body -sS -X "$method" \
      --config <(printf 'header = "Authorization: Bearer %s"\n' "$CF_API_TOKEN") \
      -H "Content-Type: application/json" \
      "$url")" || curl_rc=$?
  fi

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

echo "Checking for existing Cloudflare tunnel '${TUNNEL_NAME}'..."
list_resp="$(cf_api GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel?name=${TUNNEL_NAME}&is_deleted=false")"
tunnel_id="$(jq -r '.result[0].id // empty' <<< "$list_resp")"

if [[ -n "$tunnel_id" ]]; then
  if [[ "$FORCE_REUSE" != "1" && ( -z "$saved_tunnel_id" || "$tunnel_id" != "$saved_tunnel_id" ) ]]; then
    if [[ -z "$saved_tunnel_id" ]]; then
      echo "Error: Cloudflare tunnel '${TUNNEL_NAME}' (id: ${tunnel_id}) already exists, but no local '${SECRETS_DIR}/tunnel-id' file was found." >&2
    else
      echo "Error: Cloudflare tunnel '${TUNNEL_NAME}' (id: ${tunnel_id}) does not match saved tunnel-id '${saved_tunnel_id}' in '${SECRETS_DIR}/tunnel-id'." >&2
    fi
    echo "Refusing to overwrite its ingress configuration. Use a different TUNNEL_NAME or re-run with FORCE_REUSE=1 to take over this tunnel." >&2
    exit 1
  fi
  if [[ "$FORCE_REUSE" == "1" && "$tunnel_id" != "$saved_tunnel_id" ]]; then
    echo "FORCE_REUSE=1 set: taking over existing tunnel '${TUNNEL_NAME}' (id: ${tunnel_id}) and replacing its ingress configuration."
  else
    echo "Reusing existing tunnel '${TUNNEL_NAME}' (id: ${tunnel_id})."
  fi
else
  echo "Creating remotely managed tunnel '${TUNNEL_NAME}'..."
  create_payload="$(jq -nc --arg name "$TUNNEL_NAME" '{name: $name, config_src: "cloudflare"}')"
  create_resp="$(cf_api POST "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel" "$create_payload")"
  tunnel_id="$(jq -r '.result.id' <<< "$create_resp")"
  echo "Created tunnel '${TUNNEL_NAME}' (id: ${tunnel_id})."
fi

# Persist the tunnel id immediately, so a later failure cannot lose it
umask 077
mkdir -p "$SECRETS_DIR"
chmod 700 "$SECRETS_DIR"
printf '%s\n' "$tunnel_id" > "${SECRETS_DIR}/tunnel-id"
chmod 600 "${SECRETS_DIR}/tunnel-id"

echo "Configuring tunnel ingress: https://${LLM_HOSTNAME} -> ${ORIGIN_URL} ..."
ingress_payload="$(jq -nc \
  --arg host "$LLM_HOSTNAME" \
  --arg origin "$ORIGIN_URL" \
  '{config: {ingress: [{hostname: $host, service: $origin}, {service: "http_status:404"}]}}')"
cf_api PUT "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}/configurations" "$ingress_payload" >/dev/null

echo "Resolving Cloudflare zone '${CF_ZONE}'..."
zone_resp="$(cf_api GET "/zones?name=${CF_ZONE}")"
zone_id="$(jq -r '.result[0].id // empty' <<< "$zone_resp")"
if [[ -z "$zone_id" ]]; then
  echo "Error: zone '${CF_ZONE}' not found or not accessible with this token." >&2
  exit 1
fi

cname_target="${tunnel_id}.cfargotunnel.com"
dns_list_resp="$(cf_api GET "/zones/${zone_id}/dns_records?name=${LLM_HOSTNAME}")"
existing_record_id="$(jq -r '.result[0].id // empty' <<< "$dns_list_resp")"
existing_record_type="$(jq -r '.result[0].type // empty' <<< "$dns_list_resp")"
existing_record_content="$(jq -r '.result[0].content // empty' <<< "$dns_list_resp")"

dns_payload="$(jq -nc \
  --arg name "$LLM_HOSTNAME" \
  --arg content "$cname_target" \
  '{type: "CNAME", name: $name, content: $content, ttl: 1, proxied: true}')"

if [[ -n "$existing_record_id" ]]; then
  if [[ "$existing_record_type" != "CNAME" ]]; then
    echo "Error: DNS record '${LLM_HOSTNAME}' already exists with type '${existing_record_type}'. Remove or change it manually." >&2
    exit 1
  fi
  if [[ "${existing_record_content%.}" != *.cfargotunnel.com ]]; then
    echo "Error: CNAME record '${LLM_HOSTNAME}' points to '${existing_record_content}' (not *.cfargotunnel.com). Refusing to overwrite; remove or change it manually." >&2
    exit 1
  fi
  if [[ "${existing_record_content%.}" != "$cname_target" ]]; then
    echo "Repointing proxied CNAME ${LLM_HOSTNAME} (was: ${existing_record_content} -> now: ${cname_target}) ..."
  else
    echo "Updating proxied CNAME ${LLM_HOSTNAME} -> ${cname_target} ..."
  fi
  cf_api PUT "/zones/${zone_id}/dns_records/${existing_record_id}" "$dns_payload" >/dev/null
else
  echo "Creating proxied CNAME ${LLM_HOSTNAME} -> ${cname_target} ..."
  cf_api POST "/zones/${zone_id}/dns_records" "$dns_payload" >/dev/null
fi

echo "Fetching tunnel token (not printed)..."
token_resp="$(cf_api GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}/token")"
tunnel_token="$(jq -r '.result' <<< "$token_resp")"
if [[ -z "$tunnel_token" || "$tunnel_token" == "null" ]]; then
  echo "Error: failed to retrieve tunnel token from Cloudflare." >&2
  exit 1
fi

# Write secrets to a mode-700 directory with mode-600 files
umask 077
mkdir -p "$SECRETS_DIR"
chmod 700 "$SECRETS_DIR"

printf '%s\n' "$tunnel_token" > "${SECRETS_DIR}/tunnel-token"
printf '%s\n' "$tunnel_id" > "${SECRETS_DIR}/tunnel-id"
printf '%s\n' "$LLM_HOSTNAME" > "${SECRETS_DIR}/hostname"
chmod 600 "${SECRETS_DIR}/tunnel-token" "${SECRETS_DIR}/tunnel-id" "${SECRETS_DIR}/hostname"

if [[ ! -f "${SECRETS_DIR}/api-key" || "$ROTATE_API_KEY" == "1" ]]; then
  if command -v openssl >/dev/null 2>&1; then
    api_key="$(openssl rand -hex 32)"
  elif command -v python3 >/dev/null 2>&1; then
    api_key="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
  else
    echo "Error: need openssl or python3 to generate a random API key." >&2
    exit 1
  fi
  printf '%s\n' "$api_key" > "${SECRETS_DIR}/api-key"
  chmod 600 "${SECRETS_DIR}/api-key"
  echo "Generated new random API key at ${SECRETS_DIR}/api-key (mode 600)."
else
  echo "Keeping existing API key at ${SECRETS_DIR}/api-key (set ROTATE_API_KEY=1 to rotate)."
fi

echo
echo "Done! Secrets saved under ${SECRETS_DIR} (mode 700, files mode 600):"
echo "  - ${SECRETS_DIR}/tunnel-token  -> add to Kaggle Secrets as LLM_TUNNEL_TOKEN"
echo "  - ${SECRETS_DIR}/api-key       -> add to Kaggle Secrets as LLM_API_KEY"
echo "  - ${SECRETS_DIR}/hostname      -> https://${LLM_HOSTNAME}/v1"
echo "No secret values were printed."
