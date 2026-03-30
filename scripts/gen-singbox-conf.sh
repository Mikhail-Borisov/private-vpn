#!/usr/bin/env bash
# Generate sing-box TUN config for Keenetic router.
# Fetches secrets from VPS, parses whitelist.txt, outputs a single config.json.
# Usage: ./scripts/gen-singbox-conf.sh [output-file]
#   Without output-file: prints config to stdout.
#   With output-file:    writes config there.
#
# sing-box TUN handles both TCP and UDP — no xt_TPROXY needed.
# Use auto_route=false + manual ip rules to integrate with Keenetic's connmark routing.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../config/env.sh
source "$SCRIPT_DIR/../config/env.sh"

WHITELIST_FILE="$SCRIPT_DIR/../config/whitelist.txt"
OUTPUT_FILE="${1:-}"

# Fetch secrets from VPS
secrets=$(ssh "$VPS_SSH" "sudo cat /usr/local/etc/xray/secrets.env")
eval "$secrets"

# Client "391" is index 0
CLIENT_UUID="$UUID_0"
CLIENT_SHORT_ID="$SHORT_ID_0"

# ── Build whitelist arrays ─────────────────────────────────────────────────

domain_rules=""
ip_rules=""
# Also collect domains for DNS routing
dns_domains=""
while IFS= read -r line; do
  line="${line%%#*}"
  line="${line// /}"
  [[ -z "$line" ]] && continue
  if [[ "$line" == */* ]]; then
    [[ -n "$ip_rules" ]] && ip_rules+=","$'\n'
    ip_rules+="          \"$line\""
  else
    [[ -n "$domain_rules" ]] && domain_rules+=","$'\n'
    domain_rules+="          \"domain_suffix:.$line\""
    [[ -n "$dns_domains" ]] && dns_domains+=","$'\n'
    dns_domains+="          \"$line\""
  fi
done < "$WHITELIST_FILE"

# ── Generate config ────────────────────────────────────────────────────────

config_json=$(cat <<EOF
{
  "log": {
    "level": "warn"
  },
  "dns": {
    "servers": [
      {
        "tag": "remote",
        "address": "https://1.1.1.1/dns-query",
        "detour": "proxy"
      },
      {
        "tag": "local",
        "address": "local"
      }
    ],
    "rules": [
      {
        "domain_suffix": [
$dns_domains
        ],
        "server": "remote"
      }
    ],
    "final": "local"
  },
  "inbounds": [
    {
      "type": "tun",
      "tag": "tun-in",
      "interface_name": "tun0",
      "address": ["172.19.0.1/30"],
      "auto_route": false,
      "sniff": true
    }
  ],
  "outbounds": [
    {
      "type": "vless",
      "tag": "proxy",
      "server": "$VPS_PUBLIC_IP",
      "server_port": $XRAY_PORT,
      "uuid": "$CLIENT_UUID",
      "flow": "xtls-rprx-vision",
      "tls": {
        "enabled": true,
        "server_name": "$REALITY_TARGET_DOMAIN",
        "utls": {
          "enabled": true,
          "fingerprint": "$REALITY_TLS_FINGERPRINT"
        },
        "reality": {
          "enabled": true,
          "public_key": "$PUBLIC_KEY",
          "short_id": "$CLIENT_SHORT_ID"
        }
      }
    },
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "rules": [
      {
        "action": "sniff"
      },
      {
        "ip_is_private": true,
        "outbound": "direct"
      },
      {
        "domain_suffix": [
$domain_rules
        ],
        "outbound": "proxy"
      },
      {
        "ip_cidr": [
$ip_rules
        ],
        "outbound": "proxy"
      }
    ],
    "final": "direct",
    "auto_detect_interface": true
  }
}
EOF
)

# ── Output ─────────────────────────────────────────────────────────────────

if [[ -n "$OUTPUT_FILE" ]]; then
  mkdir -p "$(dirname "$OUTPUT_FILE")"
  echo "$config_json" > "$OUTPUT_FILE"
  echo "Wrote sing-box config to $OUTPUT_FILE"
  echo ""
  echo "Router setup:"
  echo "  1. opkg install sing-box-go"
  echo "  2. xkeen -stop"
  echo "  3. scp -P 222 $OUTPUT_FILE root@<router-ip>:/opt/etc/sing-box/config.json"
  echo "  4. sing-box run -c /opt/etc/sing-box/config.json -D /opt/etc/sing-box &"
  echo "  5. ip route add default dev tun0 table 200"
  echo "     ip rule add fwmark 0xffffaaa table 200 priority 50"
  echo "  6. Test from a policy-assigned device"
else
  echo "$config_json"
fi
