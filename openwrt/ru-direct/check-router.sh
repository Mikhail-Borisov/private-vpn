#!/usr/bin/env bash
# Validate the candidate with the Flint's installed routing-lists, dnsmasq and nft.
set -euo pipefail
if [[ $# != 1 ]]; then
    echo "Usage: bash check-router.sh SSH_ALIAS" >&2
    exit 2
fi
cd "$(dirname "$0")"

# The installed checker has a fixed base directory. Change only that assignment
# in a temporary copy so it sees the proposed TLD permissions and the live baseline.
check=$(cat <<'SH'
set -eu
stage=$(mktemp -d /tmp/ru-direct-check.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
trap 'exit 1' HUP INT TERM
cd "$stage"
tar -xf -
mkdir baseline
cp -R /etc/pbr/lists baseline/
cp /etc/pbr/validate-list.awk /etc/pbr/dnsmasq-services.conf baseline/
LC_ALL=C sort -u /etc/pbr/allowed-brand-tlds.txt extra-tlds.txt > baseline/allowed-brand-tlds.txt
checker=/usr/sbin/routing-lists
grep -Fqx 'base=/etc/pbr' "$checker" || { echo 'Unrecognized routing-lists layout' >&2; exit 1; }
sed "s|^base=/etc/pbr$|base=$stage/baseline|" "$checker" > check
sh ./check check "$stage/lists"
SH
)
tar -cf - extra-tlds.txt lists |
    timeout --kill-after=5 75 ssh -T -o BatchMode=yes -o ConnectTimeout=8 \
        -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -- "$1" "$check"
