#!/bin/sh
set -euo pipefail
umask 077

die() { printf '%s\n' "$*" >&2; exit 2; }

case "$#:${1:-}" in
    0:) mode=apply ;;
    1:check|1:source-check) mode=$1 ;;
    *) die 'Usage: sh packages.sh [check | source-check]' ;;
esac
[ "$(id -u)" -eq 0 ] || die 'Run packages.sh as root on the Flint 2.'
. /etc/openwrt_release
[ "$DISTRIB_RELEASE/$DISTRIB_TARGET/$DISTRIB_ARCH" = '25.12.6/mediatek/filogic/aarch64_cortex-a53' ] &&
    [ "$(cat /tmp/sysinfo/board_name)" = 'glinet,gl-mt6000' ] ||
    die 'This package set requires a GL-MT6000 running OpenWrt 25.12.6.'

db=/lib/apk/db/installed
official_key=/etc/apk/keys/openwrt-25.12.pem
awg_key=awg-openwrt-feed.pem
[ -r "$db" ] && [ -r /etc/apk/world ] || die 'Missing package database or world.'
tmp=''
staged=''
cleanup() {
    [ -z "$staged" ] || rm -f -- "$staged"
    [ -z "$tmp" ] || rm -rf -- "$tmp"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Lock an existing directory so a healthy run creates no lock or cache files.
exec 9</etc/apk
flock -n 9 || die 'Another Flint package installation is running.'

installed() {
    awk -v pins="$*" '
        BEGIN { count = split(pins, list, " "); for (i = 1; i <= count; i++) missing[list[i]] = 1 }
        /^P:/ { name = substr($0, 3) }
        /^V:/ { delete missing[name "=" substr($0, 3)] }
        END { for (pin in missing) exit 1 }
    ' "$db"
}

pinned_in_world() {
    for pin do grep -Fqx -e "$pin" /etc/apk/world || return 1; done
}

broken_dependencies() {
    # APK records interrupted file, script and xattr installation in its f: field.
    # A healthy database needs no solver run. Repair only this package set's closure.
    grep -q '^f:.*[fsx]' "$db" || return 0
    apk --no-network --repositories-file /dev/null query --from installed --recursive --summarize name "$@" |
        awk 'FNR == NR {
            if (/^P:/) name = substr($0, 3)
            if (/^f:.*[fsx]/) broken[name] = 1
            next
        } $0 in broken' "$db" -
}

apk_transaction() {
    apk --keys-dir "$tmp/keys" --repositories-file "$tmp/repositories" \
        --cache-dir "$tmp/cache" --cache-packages --cache-predownload --timeout 25 --wait 10 "$@" 9<&-
}

public_file_matches() {
    [ -f "$2" ] && [ -n "$(find "$2" -type f -user root -group root -perm 0644)" ] && cmp -s "$1" "$2"
}

install_public_file() {
    src=$1
    dst=$2
    if public_file_matches "$src" "$dst"; then return 0; fi
    staged=$(mktemp "$dst.XXXXXX")
    cat "$src" > "$staged"
    chown 0:0 "$staged"
    chmod 0644 "$staged"
    mv -fT "$staged" "$dst"
    staged=''
}

installed 'kernel=6.12.112~f0a7348f9cb959e1bf4d0447669b031e-r1' ||
    die 'The installed kernel ABI differs from the pinned GL-MT6000 module ABI.'
set -- 'dnsmasq-full=2.93-r4' 'smartdns=46.1-r1' 'pbr=1.2.2-r20' \
    'sing-box=1.13.21-r1' 'curl=8.23.0-r1' 'luci-app-pbr=1.2.2-r20' \
    'luci-app-smartdns=1.2023.42-r1' 'amneziawg-tools=3.1.20260812-r1' \
    'kmod-amneziawg=6.12.112.3.1.20261113.02-r1' 'luci-proto-amneziawg=3.1.1-r2' \
    'kmod-tcp-bbr=6.12.112-r1' 'tcpdump-mini=4.99.6-r1' 'iperf3=3.22-r1' \
    'usteer=2025.10.04~1d6524c6-r1' 'wpad-mbedtls=2025.08.26~ca266cc2-r7' \
    'libubox20260213=2026.11.02~ff13b89e-r1' 'bind-dig=9.20.31-r1' \
    'mtr-nojson=0.95-r3' 'nlbwmon=2025.06.02~29236be6-r1' \
    'luci-app-nlbwmon=26.331.75246~a3a5e96'

versions_ready=0
broken=''
if installed "$@"; then
    versions_ready=1
    broken=$(broken_dependencies "$@") || die 'Cannot inspect the installed dependency closure.'
fi

if [ "$mode" = source-check ]; then
    [ "$versions_ready" = 1 ] && [ -z "$broken" ] || die 'The donor package set differs from the supported versions or needs repair.'
    printf '%s  %s\n' a1a032c9db9d9d607b7ee2eed72e29016e38d7b97feb79c0e0ed50cf6a6a6b34 /rom/etc/apk/world |
        sha256sum -c - >/dev/null || die 'The donor ROM package world differs from the stock Flint image.'
    awk -v pins="$*" '
        BEGIN {
            n = split(pins, list, " ")
            for (i = 1; i <= n; i++) {
                split(list[i], parts, "=")
                managed[list[i]] = managed[parts[1]] = parts[1]
            }
        }
        FNR == NR { stock[$0] = 1; next }
        $0 == "!wpad-basic-mbedtls" { next }
        $0 in managed { seen[managed[$0]] = 1; next }
        $0 in stock { seen[$0] = 1; next }
        { print "Unmanaged donor package constraint: " $0; bad = 1 }
        END {
            # dnsmasq-full provides the stock dnsmasq dependency.
            if ("dnsmasq-full" in seen) seen["dnsmasq"] = 1
            if ("wpad-mbedtls" in seen) seen["wpad-basic-mbedtls"] = 1
            for (entry in stock) {
                key = (entry in managed) ? managed[entry] : entry
                if (!(key in seen)) { print "Missing factory package constraint: " entry; bad = 1 }
            }
            exit bad
        }
    ' /rom/etc/apk/world /etc/apk/world >&2 || die 'The installer cannot reproduce the donor package world.'
    exit 0
fi

inputs=$(CDPATH='' cd -- "$(dirname -- "$0")/packages" && pwd) || die 'Missing public package inputs.'
[ -s "$inputs/openwrt.list" ] && [ -s "$inputs/awg.list" ] || die 'Missing repository list.'
printf '%s  %s\n' a71810e45492ceee99df86a72e05c78400d04c3159cc6145a23824cd66e0a239 "$inputs/$awg_key" |
    sha256sum -c - >/dev/null || die 'The bundled AmneziaWG signing key has the wrong fingerprint.'
printf '%s  %s\n' 27d61d827d64ccf2f46dce5f52aec6279404d4a00686dafb22f52f3b4ee675f8 "$official_key" |
    sha256sum -c - >/dev/null || die 'The stock OpenWrt release signing key has the wrong fingerprint.'

packages_ready=0
if [ "$versions_ready" = 1 ] && pinned_in_world "$@"; then packages_ready=1; fi
if [ "$mode" = check ]; then
    [ "$packages_ready" = 1 ] && [ -z "$broken" ] && public_file_matches "$inputs/$awg_key" "/etc/apk/keys/$awg_key" &&
        public_file_matches "$inputs/awg.list" /etc/apk/repositories.d/awg.list || exit 1
    exit 0
fi

if [ "$packages_ready" = 0 ] || [ -n "$broken" ]; then
    tmp=$(mktemp -d /tmp/flint-packages.XXXXXX)
    mkdir "$tmp/keys" "$tmp/cache"
    cp "$official_key" "$inputs/$awg_key" "$tmp/keys/"
    cat "$inputs/openwrt.list" "$inputs/awg.list" > "$tmp/repositories"
    # Replace the factory Wi-Fi package in the same authenticated transaction.
    if [ "$packages_ready" = 0 ]; then
        apk_transaction add "$@" '!wpad-basic-mbedtls'
        broken=$(broken_dependencies "$@") || die 'Cannot inspect the installed dependency closure.'
    fi
    if [ -n "$broken" ]; then
        # Names come from apk, one package name per line.
        apk_transaction fix $broken
        broken=$(broken_dependencies "$@") || die 'Cannot verify repaired dependencies.'
        [ -z "$broken" ] || die 'A managed package still needs repair.'
    fi
    installed "$@" && pinned_in_world "$@" || die 'The requested package versions did not converge.'
fi

install_public_file "$inputs/$awg_key" "/etc/apk/keys/$awg_key"
install_public_file "$inputs/awg.list" /etc/apk/repositories.d/awg.list
