#!/usr/bin/env bash
# test_ufw_parser.sh — unit tests for bootstrap.sh's broad 80/443 ufw rule parser.
# Extracts the exact awk program between BROAD_UFW_AWK_BEGIN and BROAD_UFW_AWK_END from
# scripts/bootstrap.sh and runs it on sample `ufw status numbered` output using RFC 5737 / RFC 3849
# documentation IP ranges only.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BOOTSTRAP="$SCRIPT_DIR/bootstrap.sh"

awk_prog=$(sed -n '/# BROAD_UFW_AWK_BEGIN/,/# BROAD_UFW_AWK_END/p' "$BOOTSTRAP")
[ -n "$awk_prog" ] || { echo "FAIL: could not extract BROAD_UFW_AWK block from $BOOTSTRAP" >&2; exit 1; }

sample_ufw=$(cat <<'EOF'
Status: active

     To                         Action      From
     --                         ------      ----
[ 1] 22/tcp                     ALLOW IN    Anywhere                   # ssh
[ 2] 80/tcp                     ALLOW IN    192.0.2.0/24               # cloudflare
[ 3] 80/tcp                     ALLOW IN    Anywhere
[ 4] 443                        ALLOW IN    Anywhere
[ 5] 80/tcp (v6)                ALLOW IN    Anywhere (v6)
[ 6] 443 (v6)                   ALLOW IN    Anywhere (v6)
[ 7] 80,443/tcp                 ALLOW IN    Anywhere
[ 8] 80,443/tcp (v6)            ALLOW IN    Anywhere (v6)
[ 9] 443/tcp on ens5            ALLOW IN    Anywhere
[10] 80/tcp on ens5 (v6)        ALLOW IN    Anywhere (v6)
[11] 8080/tcp                   ALLOW IN    Anywhere
[12] 4430/tcp                   ALLOW IN    Anywhere
[13] Nginx Full                 ALLOW IN    Anywhere
[14] Nginx Full (v6)            ALLOW IN    Anywhere (v6)
[15] Apache Full                ALLOW IN    Anywhere
[16] WWW Full (v6)              ALLOW IN    Anywhere (v6)
[17] 443/tcp                    DENY IN     Anywhere
[18] 443/tcp                    ALLOW OUT   Anywhere
[19] 80,443/tcp                 ALLOW IN    198.51.100.0/24
[20] 443/tcp (v6)               ALLOW IN    2001:db8::/32              # cloudflare
[21] 80:90/tcp                  ALLOW IN    Anywhere
[22] 400:450/tcp (v6)           ALLOW IN    Anywhere (v6)
[23] 1000:2000/tcp              ALLOW IN    Anywhere
[24] Anywhere                   ALLOW IN    Anywhere
[25] Anywhere (v6)              ALLOW IN    Anywhere (v6)
[26] 443/tcp                    LIMIT IN    Anywhere
[27] 22/tcp                     LIMIT IN    Anywhere
[28] Anywhere on tailscale0     ALLOW IN    Anywhere
[29] Anywhere on tailscale0 (v6) ALLOW IN   Anywhere (v6)
EOF
)

actual=$(printf '%s\n' "$sample_ufw" | awk "$awk_prog" | cut -d'|' -f1 | sort -n | tr '\n' ' ' | sed 's/ $//')
expected="3 4 5 6 7 8 9 10 13 14 15 16 21 22 24 25 26"

if [ "$actual" = "$expected" ]; then
  echo "PASS  broad ufw parser matched exact expected rule numbers: [$actual]"
else
  echo "FAIL  broad ufw parser mismatch" >&2
  echo "  expected: [$expected]" >&2
  echo "  actual:   [$actual]" >&2
  exit 1
fi
