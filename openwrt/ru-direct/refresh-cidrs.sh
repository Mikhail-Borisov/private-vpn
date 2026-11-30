#!/usr/bin/env bash
# Refresh on Ubuntu with Bash, curl, coreutils, flock and Python 3.
set -euo pipefail
export LC_ALL=C

dest=$(cd "$(dirname "$0")" && pwd)
exec 9< "$dest/refresh-cidrs.sh"
flock -w 10 9 || { echo "Another CIDR refresh is running" >&2; exit 1; }
work=$(mktemp -d "${TMPDIR:-/tmp}/ru-direct.XXXXXXXX")
pending=
cleanup() {
    if [[ -n $pending ]]; then rm -f -- "$pending"; fi
    rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
cd "$work"

release=https://github.com/sapics/ip-location-db/releases/download
curl_opts=(--fail --silent --show-error --location --proto '=https' --proto-redir '=https'
           --connect-timeout 8 --max-time 75 --retry 1 --retry-max-time 90)
for family in 4 6; do
    file="server-country-ipv${family}-cidr.csv"
    curl "${curl_opts[@]}" --output "$file" "$release/latest/$file"
    curl "${curl_opts[@]}" --output "$file.sha256" "$release/checksum/$file.sha256"
    read -r digest name extra < "$file.sha256"
    if [[ ! $digest =~ ^[[:xdigit:]]{64}$ || $name != "$file" || -n $extra ]]; then
        echo "Unexpected checksum record for $file" >&2
        exit 1
    fi
    printf '%s  %s\n' "$digest" "$file" >> CIDR-SOURCES.sha256
done
sha256sum --check CIDR-SOURCES.sha256

python3 - <<'PY'
import csv
from ipaddress import IPv4Network, IPv6Network, collapse_addresses, ip_network


def write_networks(filename, networks):
    with open(filename, "w", encoding="ascii") as output:
        output.writelines(f"{net}\n" for net in networks)


# These are the exact ranges rejected by the Flint routing-lists IPv4 validator.
# Its last VPN set must cover every other address, including future allocations.
excluded = [IPv4Network(prefix) for prefix in (
    "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
    "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16", "198.18.0.0/15",
    "224.0.0.0/3",
)]
fallback = [IPv4Network("0.0.0.0/0")]
for local in excluded:
    parent = next(net for net in fallback if local.subnet_of(net))
    fallback.remove(parent)
    fallback.extend(parent.address_exclude(local))
write_networks("vpn-cidrs-v4.txt", sorted(fallback))

global_v6 = IPv6Network("2000::/3")
for family in (4, 6):
    source = f"server-country-ipv{family}-cidr.csv"
    domestic = []
    with open(source, newline="", encoding="ascii") as rows:
        for prefix, country in csv.reader(rows):
            if country != "RU":
                continue
            net = ip_network(prefix)
            if net.version != family or not net.is_global or net.is_multicast:
                raise ValueError(f"Unexpected RU prefix in {source}: {net}")
            if family == 4 and any(net.overlaps(local) for local in excluded):
                raise ValueError(f"RU prefix overlaps a local/reserved range: {net}")
            if family == 6 and not net.subnet_of(global_v6):
                raise ValueError(f"RU prefix outside global IPv6 unicast: {net}")
            domestic.append(net)
    if not domestic:
        raise ValueError(f"No RU prefixes in {source}")
    write_networks(f"wan-russian-cidrs-v{family}.txt", collapse_addresses(domestic))
PY

# Publish only after both source files and both families have passed validation.
# Git distributes the resulting files together in one revision.
for path in lists/wan-russian-cidrs-v4.txt lists/vpn-cidrs-v4.txt wan-russian-cidrs-v6.txt CIDR-SOURCES.sha256; do
    file=${path##*/}
    if ! cmp -s "$file" "$dest/$path"; then
        pending=$(mktemp "$dest/$path.XXXXXXXX")
        install -m 0644 "$file" "$pending"
        mv -f -- "$pending" "$dest/$path"
        pending=
    fi
done
