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
vantage=luci-app-vantage
vantage_theme=luci-theme-vantage
vantage_version=1.3.0-r1
vantage_id='Q1YR3gbfEJQpO8IkiIQBk9JESCoYU='
vantage_theme_id='Q1NR6+ep24CmG+cil1k8X0vvSzcpQ='
previous_theme=luci-theme-argon
previous_theme_pin="$previous_theme><Q1xL3wegS4NyhTNcUhYO2WaTQEPu0="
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
        /^C:/ { hash = substr($0, 3) }
        /^P:/ { name = substr($0, 3) }
        /^V:/ { delete missing[name "=" substr($0, 3)] }
        /^$/ { delete missing[name "><" hash]; name = hash = "" }
        END { delete missing[name "><" hash]; for (pin in missing) exit 1 }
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

download_ui_packages() {
    local package release_url
    mkdir -p "$tmp/ui-cache"
    release_url="https://github.com/anothaDev/luci-theme-vantage/releases/download/v${vantage_version%-r*}"
    for package in "$vantage" "$vantage_theme"; do
        curl -fLsS --connect-timeout 8 --max-time 45 -o "$tmp/$package-$vantage_version.apk" \
            "$release_url/$package-$vantage_version.apk"
    done
    printf '%s  %s\n' \
        fd186cec43cf0d943cee14acd7c05d0a9f51dc80308b7d06d76c1bb7eb97c951 "$tmp/$vantage-$vantage_version.apk" \
        1ae2d8ae0068a5e1285f6933477623cfd1a13898456fd46b2c5f57d7dd032733 "$tmp/$vantage_theme-$vantage_version.apk" |
        sha256sum -c - || die 'A LuCI release APK has the wrong SHA-256 digest.'
}

ui_apk() {
    # Unsigned release artifacts are checked byte-for-byte before this offline transaction.
    apk --repositories-file /dev/null --no-network --allow-untrusted \
        --cache-dir "$tmp/ui-cache" --cache-packages --wait 10 "$@" 9<&-
}

ui_packages_ready() {
    installed "$vantage=$vantage_version" "$vantage_theme=$vantage_version" \
        "$vantage><$vantage_id" "$vantage_theme><$vantage_theme_id" &&
        pinned_in_world "$vantage><$vantage_id" "$vantage_theme><$vantage_theme_id"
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
    'mtr-nojson=0.95-r3' 'ethtool=6.15-r1' 'umdns=2026.10.04~defe7ccf-r1' \
    'luci-app-statistics=26.331.75246~a3a5e96' 'luci-app-usteer=26.331.75246~a3a5e96' \
    'luci-mod-dashboard=26.331.75246~a3a5e96' \
    'luci-app-ddns=26.331.75246~a3a5e96' 'ddns-scripts=2.8.7-r1' 'ddns-scripts-services=2.8.7-r1' \
    'ucode-mod-rtnl=2026.07.09~b885dd0f-r3' 'ucode-mod-nl80211=2026.07.09~b885dd0f-r3'

versions_ready=0
ui_ready=0
previous_theme_pinned=0
monitor_packages=$(awk -F: '$1 == "P" && ($2 == "nlbwmon" || $2 == "luci-app-nlbwmon") { print $2 }' "$db")
broken=''
if installed "$@"; then versions_ready=1; fi
if ui_packages_ready; then ui_ready=1; fi
if pinned_in_world "$previous_theme_pin"; then previous_theme_pinned=1; fi
if [ "$versions_ready$ui_ready" = 11 ]; then
    broken=$(broken_dependencies "$@" "$vantage" "$vantage_theme") || die 'Cannot inspect the installed dependency closure.'
fi

if [ "$mode" = source-check ]; then
    [ -z "$monitor_packages" ] || die 'Remove Bandwidth Monitor before capturing.'
    [ "$versions_ready$ui_ready" = 11 ] && [ -z "$broken" ] ||
        die 'The donor package set differs from the supported versions or needs repair.'
    printf '%s  %s\n' a1a032c9db9d9d607b7ee2eed72e29016e38d7b97feb79c0e0ed50cf6a6a6b34 /rom/etc/apk/world |
        sha256sum -c - >/dev/null || die 'The donor ROM package world differs from the stock Flint image.'
    awk -v pins="$*" -v app="$vantage><$vantage_id" -v theme="$vantage_theme><$vantage_theme_id" '
        BEGIN {
            n = split(pins, list, " ")
            for (i = 1; i <= n; i++) {
                split(list[i], parts, "=")
                managed[list[i]] = managed[parts[1]] = parts[1]
            }
        }
        FNR == NR { stock[$0] = 1; next }
        $0 == "!wpad-basic-mbedtls" { next }
        $0 == app || $0 == theme { next }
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
    [ -z "$monitor_packages" ] || exit 1
    [ "$packages_ready$ui_ready$previous_theme_pinned" = 110 ] && [ -z "$broken" ] &&
        public_file_matches "$inputs/$awg_key" "/etc/apk/keys/$awg_key" &&
        public_file_matches "$inputs/awg.list" /etc/apk/repositories.d/awg.list || exit 1
    exit 0
fi

if [ "$packages_ready$ui_ready" != 11 ] || [ -n "$broken" ]; then
    tmp=$(mktemp -d /tmp/flint-packages.XXXXXX)
    mkdir "$tmp/keys" "$tmp/cache"
    cp "$official_key" "$inputs/$awg_key" "$tmp/keys/"
    cat "$inputs/openwrt.list" "$inputs/awg.list" > "$tmp/repositories"
    # Replace the factory Wi-Fi package in the same authenticated transaction.
    if [ "$packages_ready" = 0 ]; then
        apk_transaction add "$@" '!wpad-basic-mbedtls'
    fi
    if [ "$ui_ready" = 0 ]; then
        download_ui_packages
        (cd "$tmp" && ui_apk add "./$vantage-$vantage_version.apk" "./$vantage_theme-$vantage_version.apk")
    fi
    broken=$(broken_dependencies "$@" "$vantage" "$vantage_theme") || die 'Cannot inspect the installed dependency closure.'
    if [ -n "$broken" ]; then
        broken_signed=$(printf '%s\n' "$broken" | awk -v app="$vantage" -v theme="$vantage_theme" '$0 != app && $0 != theme')
        broken_ui=$(printf '%s\n' "$broken" | awk -v app="$vantage" -v theme="$vantage_theme" '$0 == app || $0 == theme')
        # Names come from apk, one package name per line.
        if [ -n "$broken_signed" ]; then apk_transaction fix $broken_signed; fi
        if [ -n "$broken_ui" ]; then
            [ -d "$tmp/ui-cache" ] || download_ui_packages
            # apk fix reads local packages from its cache by their APK identity prefix.
            cp "$tmp/$vantage-$vantage_version.apk" "$tmp/ui-cache/$vantage-$vantage_version.611de06d.apk"
            cp "$tmp/$vantage_theme-$vantage_version.apk" "$tmp/ui-cache/$vantage_theme-$vantage_version.351ebe7a.apk"
            ui_apk fix $broken_ui
        fi
        broken=$(broken_dependencies "$@" "$vantage" "$vantage_theme") || die 'Cannot verify repaired dependencies.'
        [ -z "$broken" ] || die 'A managed package still needs repair.'
    fi
    installed "$@" && pinned_in_world "$@" && ui_packages_ready || die 'The requested package versions did not converge.'
fi

if pinned_in_world "$previous_theme_pin"; then
    # Release the previous kit's Argon pin after Vantage is ready. APK preserves
    # the explicit constraints and dependencies of the remaining packages.
    apk --repositories-file /dev/null --no-network --wait 10 del "$previous_theme" 9<&-
    ! pinned_in_world "$previous_theme_pin" || die 'The previous theme pin was not removed.'
fi

if [ -n "$monitor_packages" ]; then
    apk --repositories-file /dev/null --no-network --wait 10 del $monitor_packages 9<&-
    if grep -Eq '^P:(nlbwmon|luci-app-nlbwmon)$' "$db"; then
        die 'Another installed package still requires Bandwidth Monitor.'
    fi
fi

install_public_file "$inputs/$awg_key" "/etc/apk/keys/$awg_key"
install_public_file "$inputs/awg.list" /etc/apk/repositories.d/awg.list
