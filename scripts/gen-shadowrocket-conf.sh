#!/usr/bin/env bash
# Generate a Shadowrocket .conf file from config/whitelist.txt.
# Usage: ./scripts/gen-shadowrocket-conf.sh > shadowrocket.conf
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WHITELIST_FILE="${SCRIPT_DIR}/../config/whitelist.txt"

if [[ ! -f "$WHITELIST_FILE" ]]; then
  echo "ERROR: $WHITELIST_FILE not found." >&2
  exit 1
fi

cat << 'HEADER'
[General]
bypass-system = true
skip-proxy = 192.168.0.0/16, 10.0.0.0/8, 172.16.0.0/12, 100.64.0.0/10, localhost, *.local
bypass-tun = 10.0.0.0/8, 100.64.0.0/10, 172.16.0.0/12, 192.168.0.0/16
dns-server = system
ipv6 = false

[Rule]
# LAN
IP-CIDR,192.168.0.0/16,DIRECT
IP-CIDR,10.0.0.0/8,DIRECT
IP-CIDR,172.16.0.0/12,DIRECT
IP-CIDR,100.64.0.0/10,DIRECT
IP-CIDR,127.0.0.0/8,DIRECT

# Whitelisted domains → PROXY
HEADER

while IFS= read -r line; do
  line="${line%%#*}"
  line="${line// /}"
  [[ -z "$line" ]] && continue
  if [[ "$line" == */* ]]; then
    echo "IP-CIDR,$line,PROXY"
  else
    echo "DOMAIN-SUFFIX,$line,PROXY"
  fi
done < "$WHITELIST_FILE"

cat << 'FOOTER'

# Everything else → DIRECT
FINAL,DIRECT
FOOTER
