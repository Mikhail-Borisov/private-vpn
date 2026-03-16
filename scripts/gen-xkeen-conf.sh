#!/usr/bin/env bash
# Generate XKeen config files for Keenetic router.
# Fetches secrets from VPS, outputs three JSON files to stdout or a directory.
# Usage: ./scripts/gen-xkeen-conf.sh [output-dir]
#   Without output-dir: prints all configs to stdout.
#   With output-dir:    writes 03_inbounds.json, 04_outbounds.json, 05_routing.json there.
#
# NOTE: XKeen only handles TCP (iptables REDIRECT). QUIC (UDP 443) bypasses it.
# Disable QUIC client-side: chrome://flags/#enable-quic → Disabled
# TPROXY is not available on Keenetic (no xt_TPROXY kernel module).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../config/env.sh
source "$SCRIPT_DIR/../config/env.sh"

WHITELIST_FILE="$SCRIPT_DIR/../config/whitelist.txt"
OUTPUT_DIR="${1:-}"

# Fetch secrets from VPS
secrets=$(ssh "$VPS_SSH" "sudo cat /usr/local/etc/xray/secrets.env")
eval "$secrets"

# Client "391" is index 0
CLIENT_UUID="$UUID_0"
CLIENT_SHORT_ID="$SHORT_ID_0"

# ── Build routing arrays ────────────────────────────────────────────────────

domains=""
ips=""
while IFS= read -r line; do
  line="${line%%#*}"
  line="${line// /}"
  [[ -z "$line" ]] && continue
  if [[ "$line" == */* ]]; then
    [[ -n "$ips" ]] && ips+=","$'\n'
    ips+="          \"${line}\""
  else
    [[ -n "$domains" ]] && domains+=","$'\n'
    domains+="          \"domain:${line}\""
  fi
done < "$WHITELIST_FILE"

# ── Generate outbounds ──────────────────────────────────────────────────────

outbounds_json=$(cat <<EOF
{
  "outbounds": [
    {
      "protocol": "vless",
      "tag": "vless-reality",
      "settings": {
        "vnext": [
          {
            "address": "$VPS_PUBLIC_IP",
            "port": $XRAY_PORT,
            "users": [
              {
                "id": "$CLIENT_UUID",
                "encryption": "none",
                "flow": ""
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "xhttp",
        "xhttpSettings": {
          "path": "$XHTTP_PATH"
        },
        "security": "reality",
        "realitySettings": {
          "fingerprint": "$REALITY_TLS_FINGERPRINT",
          "serverName": "$REALITY_TARGET_DOMAIN",
          "publicKey": "$PUBLIC_KEY",
          "shortId": "$CLIENT_SHORT_ID"
        }
      }
    }
  ]
}
EOF
)

# ── Generate routing ────────────────────────────────────────────────────────

routing_json=$(cat <<EOF
{
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "domain": [
$domains
        ],
        "outboundTag": "vless-reality"
      },
      {
        "type": "field",
        "ip": [
$ips
        ],
        "outboundTag": "vless-reality"
      }
    ]
  }
}
EOF
)

# ── Generate inbounds (TCP redirect, QUIC dropped at iptables level) ──────

inbounds_json=$(cat <<'INBOUNDS_EOF'
{
  "inbounds": [
    {
      "tag": "redirect",
      "port": 61219,
      "protocol": "dokodemo-door",
      "settings": {
        "network": "tcp",
        "followRedirect": true
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls"]
      }
    }
  ]
}
INBOUNDS_EOF
)

# ── Output ──────────────────────────────────────────────────────────────────

if [[ -n "$OUTPUT_DIR" ]]; then
  mkdir -p "$OUTPUT_DIR"
  echo "$inbounds_json" > "$OUTPUT_DIR/03_inbounds.json"
  echo "$outbounds_json" > "$OUTPUT_DIR/04_outbounds.json"
  echo "$routing_json" > "$OUTPUT_DIR/05_routing.json"
  echo "Wrote $OUTPUT_DIR/03_inbounds.json"
  echo "Wrote $OUTPUT_DIR/04_outbounds.json"
  echo "Wrote $OUTPUT_DIR/05_routing.json"
  echo ""
  echo "Copy these to the Keenetic router:"
  echo "  scp -P 222 $OUTPUT_DIR/03_inbounds.json $OUTPUT_DIR/04_outbounds.json $OUTPUT_DIR/05_routing.json root@<router-ip>:/opt/etc/xray/configs/"
  echo "  ssh -p 222 root@<router-ip> 'xkeen -restart'"
else
  echo "=== 03_inbounds.json ==="
  echo "$inbounds_json"
  echo ""
  echo "=== 04_outbounds.json ==="
  echo "$outbounds_json"
  echo ""
  echo "=== 05_routing.json ==="
  echo "$routing_json"
fi
