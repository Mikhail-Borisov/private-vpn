#!/bin/sh
# Run on OpenWrt's BusyBox ash.
set -eu
set -o pipefail
umask 077

die() { echo "flint2: $*" >&2; exit 2; }

[ "$#" -eq 2 ] || die "usage: sh install.sh {capture|apply|check} PRIVATE_DIRECTORY"
action=$1
case "$action" in capture|apply|check) ;; *) die "unknown action: $action";; esac
kit=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
dir=$(dirname -- "$2")
name=$(basename -- "$2")
case "$name" in ''|.|..|/) die "choose a bundle directory name";; esac
bundle=$(CDPATH= cd -- "$dir" && pwd -P)/$name

[ "$(id -u)" = 0 ] || die "run as root on the Flint"
. /etc/openwrt_release
[ "$(cat /tmp/sysinfo/board_name)" = glinet,gl-mt6000 ] &&
    [ "$DISTRIB_RELEASE" = 25.12.6 ] && [ "$DISTRIB_TARGET" = mediatek/filogic ] ||
    die "this installer requires a Flint 2 running OpenWrt 25.12.6 (mediatek/filogic)"

# The live profile switcher and routing list updater take this same lock.
exec 9>>/var/lock/vpn-profile.lock
flock -n 9 || die "a profile switch, list update or installer is running"
[ ! -e /etc/vpn-profile/rollback ] || die "resolve the pending VPN profile recovery first"
pending_uci=$(uci changes) || die "could not read pending UCI changes"
[ -z "$pending_uci" ] || die "commit or revert pending UCI changes first"
unset pending_uci

work=$(mktemp -d /tmp/flint2-install.XXXXXX)
publication=
boot_tmp=
cleanup() {
    [ -z "$boot_tmp" ] || rm -f -- "$boot_tmp"
    [ -z "$publication" ] || rm -rf -- "$publication"
    rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' HUP INT TERM

service_state() {
    if "/etc/init.d/$1" enabled >/dev/null 2>&1; then echo enable; else echo disable; fi
}

inventory_services() {
    local service name
    for service in /etc/init.d/*; do
        [ -f "$service" ] && [ -x "$service" ] || continue
        name=${service##*/}
        case "$name" in *[!A-Za-z0-9_@.+-]*|.|..) die "unsupported init script name";; esac
        printf '%s %s\n' "$(service_state "$name")" "$name"
    done
}

checksums() {
    (cd -- "$1" && sha256sum config.tar.gz state.json services)
}

verify_bundle() {
    local config
    [ -d "$bundle" ] && [ ! -L "$bundle" ] || die "missing private bundle directory"
    for file in SHA256SUMS config.tar.gz state.json services; do
        [ -s "$bundle/$file" ] && [ -f "$bundle/$file" ] && [ ! -L "$bundle/$file" ] ||
            die "missing or invalid bundle member: $file"
    done
    checksums "$bundle" > "$work/sums"
    cmp -s "$work/sums" "$bundle/SHA256SUMS" || die "bundle checksum mismatch"
    awk 'NF != 2 || $1 !~ /^(enable|disable)$/ || $2 !~ /^[A-Za-z0-9_@.+-]+$/ ||
         $2 == "." || $2 == ".." || seen[$2]++ { exit 1 }' "$bundle/services" ||
        die "invalid service inventory"
    grep -qx 'enable done' "$bundle/services" || die "bundle must enable OpenWrt boot completion"
    grep -Eqx '(enable|disable) usteer' "$bundle/services" ||
        die "this capture predates band steering; use its matching installer or capture the configured Flint again"
    grep -Eqx '(enable|disable) nlbwmon' "$bundle/services" ||
        die "this capture predates bandwidth monitoring; use its matching installer or capture the configured Flint again"
    for config in luci vantage vantage_theme; do
        [ "$(jsonfilter -i "$bundle/state.json" -e "@.entries[\"/etc/config/$config\"].type")" = file ] ||
            die "this capture omits /etc/config/$config; use its matching installer or capture the configured Flint again"
    done
}

capture() {
    local tree link file once profile selected
    [ ! -e /sysupgrade.tgz ] && [ ! -L /sysupgrade.tgz ] &&
        [ ! -e /tmp/sysupgrade.tar ] && [ ! -L /tmp/sysupgrade.tar ] ||
        die "a boot restore is pending on the source"
    [ ! -e /etc/uci-defaults/98-flint2-services ] && [ ! -L /etc/uci-defaults/98-flint2-services ] ||
        die "the source has an unfinished service restore"
    [ ! -e /tmp/sysupgrade.conffiles ] || die "sysupgrade is building another backup"
    sh "$kit/packages.sh" source-check || die "the source does not match the pinned package set"
    tree=$work/tree
    mkdir "$tree"
    sysupgrade -l > "$work/paths"
    for link in /etc/rc.d/[SK][0-9][0-9]*; do
        [ ! -L "$link" ] || printf '%s\n' "$link" >> "$work/paths"
    done
    ucode "$kit/state.uc" prepare "$work/paths" "$tree" > "$work/relative"
    tar -C / -c -T "$work/relative" | tar -C "$tree" -x
    for file in etc/config/network etc/config/wireless etc/config/usteer etc/config/system \
                etc/config/dhcp etc/config/firewall etc/config/nlbwmon \
                etc/config/luci etc/config/vantage etc/config/vantage_theme \
                etc/config/pbr etc/config/smartdns etc/config/sing-box etc/vpn-profile/selected \
                etc/init.d/vpn-profile-recovery usr/libexec/vpn-engine usr/sbin/vpn \
                usr/sbin/dns-check usr/sbin/routing-lists etc/pbr/service-lists.sh \
                etc/pbr/readiness.sh etc/pbr/validate-list.awk etc/pbr/allowed-brand-tlds.txt \
                etc/pbr/dnsmasq-services.conf etc/pbr/lists/vpn-blocked-domains.txt \
                etc/pbr/lists/vpn-services-domains.txt etc/pbr/lists/vpn-cidrs-v4.txt \
                etc/pbr/lists/wan-russian-domains.txt etc/pbr/lists/wan-russian-cidrs-v4.txt; do
        [ -f "$tree/$file" ] || die "the source backup is missing /$file"
    done
    for profile in /etc/sing-box/profiles/*.json; do
        [ ! -f "$profile" ] || [ -f "$tree$profile" ] || die "the source backup omits $profile"
    done
    selected=$(cat "$tree/etc/vpn-profile/selected")
    case "$selected" in
        build|off) ;;
        blancvpn-[a-z][a-z])
            [ -f "$tree/etc/sing-box/profiles/$selected.json" ] ||
                die "the source backup is missing the selected profile"
            ;;
        *) die "unknown VPN selection on the source";;
    esac
    inventory_services > "$work/services"
    grep -qx 'enable done' "$work/services" || die "the source has disabled OpenWrt boot completion"
    grep -Eqx '(enable|disable) usteer' "$work/services" || die "the source is missing the usteer init script"
    grep -Eqx '(enable|disable) nlbwmon' "$work/services" || die "the source is missing the nlbwmon init script"
    ucode "$kit/state.uc" describe "$tree" > "$work/state.json"
    ucode "$kit/state.uc" check "$work/state.json" ||
        die "source files changed during capture; retry"
    inventory_services > "$work/services.after"
    cmp -s "$work/services" "$work/services.after" || die "service settings changed during capture; retry"

    if [ -e "$bundle" ] || [ -L "$bundle" ]; then
        verify_bundle
        cmp -s "$work/state.json" "$bundle/state.json" && cmp -s "$work/services" "$bundle/services" ||
            die "the existing capture differs; use a new directory"
        echo "Capture already current."
        return
    fi

    # This file runs at S10 on a restore boot and is removed by OpenWrt on success.
    # The persistent state inventory above deliberately contains only its parent.
    once=$tree/etc/uci-defaults/98-flint2-services
    [ ! -e "$once" ] && [ ! -L "$once" ] || die "an earlier service restore is unfinished"
    cat > "$once" <<'BOOT'
#!/bin/sh
while read -r desired service; do
    script=/etc/init.d/$service
    [ -x "$script" ] || { logger -t flint2 "Missing init script $service"; exit 1; }
    if "$script" enabled >/dev/null 2>&1; then actual=enable; else actual=disable; fi
    [ "$actual" = "$desired" ] || "$script" "$desired" || exit 1
done <<'FLINT2_SERVICES'
BOOT
    cat "$work/services" >> "$once"
    printf '%s\n' FLINT2_SERVICES 'exit 0' >> "$once"
    chmod 0700 "$once"

    publication=$(mktemp -d "${bundle%/*}/.flint2-capture.XXXXXX")
    (cd "$tree" && find . -mindepth 1 -maxdepth 1 | sort > "$work/roots" &&
        tar -czf "$publication/config.tar.gz" -T "$work/roots")
    cp "$work/state.json" "$work/services" "$publication/"
    checksums "$publication" > "$publication/SHA256SUMS"
    printf '*\n' > "$publication/.gitignore"
    mv -Tn -- "$publication" "$bundle"
    [ ! -d "$publication" ] || die "the destination appeared during capture"
    publication=
    echo "Captured private configuration in $bundle"
}

if [ "$action" = capture ]; then capture; exit 0; fi
verify_bundle

# Never replace another sysupgrade or restore job. An identical pending archive
# permits recovery if the original SSH session ended just after publication.
[ ! -e /tmp/sysupgrade.tar ] && [ ! -L /tmp/sysupgrade.tar ] || die "another boot restore is pending"
pending=0
if [ -e /sysupgrade.tgz ] || [ -L /sysupgrade.tgz ]; then
    [ -f /sysupgrade.tgz ] && [ ! -L /sysupgrade.tgz ] &&
        cmp -s "$bundle/config.tar.gz" /sysupgrade.tgz || die "a different boot restore is pending"
    pending=1
fi

files_differ=0
ucode "$kit/state.uc" check "$bundle/state.json" || files_differ=$?
[ "$files_differ" -le 1 ] || die "could not reconcile the file inventory"
if [ -e /etc/uci-defaults/98-flint2-services ]; then files_differ=1; fi
services_differ=0
while read -r desired service; do
    if [ ! -x "/etc/init.d/$service" ] || [ "$(service_state "$service")" != "$desired" ]; then
        services_differ=1
    fi
done < "$bundle/services"
packages_differ=0
sh "$kit/packages.sh" check || packages_differ=$?
[ "$packages_differ" -le 1 ] || die "could not check pinned packages"

staging=/.flint2-restore.new
if [ "$action" = apply ] && { [ -e "$staging" ] || [ -L "$staging" ]; }; then
    [ -f "$staging" ] && [ ! -L "$staging" ] || die "unexpected restore staging path"
    rm -f -- "$staging"
    echo "Removed an interrupted restore copy."
fi
if [ "$files_differ$services_differ$packages_differ$pending" = 0000 ]; then
    echo "Already current."
    exit 0
fi
if [ "$action" = check ]; then
    printf 'Files differ=%s, service settings differ=%s, packages differ=%s, reboot pending=%s\n' \
        "$files_differ" "$services_differ" "$packages_differ" "$pending"
    exit 1
fi
if [ "$packages_differ" = 1 ]; then
    sh "$kit/packages.sh" 9>&-
    # Package hooks can create previously missing target paths.
    rc=0
    ucode "$kit/state.uc" check "$bundle/state.json" > /dev/null || rc=$?
    [ "$rc" -le 1 ] || die "package installation created a conflicting restore path"
fi
if [ "$pending" = 0 ]; then
    # Native preinit extracts this file before networking starts. S95done
    # removes it after boot. Publish only a complete, verified archive.
    (set -C; : > "$staging") || die "could not reserve the restore staging file"
    boot_tmp=$staging
    cat "$bundle/config.tar.gz" > "$boot_tmp"
    expected=$(awk '$2 == "config.tar.gz" { print $1 }' "$work/sums")
    printf '%s  %s\n' "$expected" "$boot_tmp" | sha256sum -c - >/dev/null ||
        die "the private archive changed during apply"
    sync
    ln "$boot_tmp" /sysupgrade.tgz || die "could not publish the pending restore"
    rm -f -- "$boot_tmp"
    boot_tmp=
    sync
fi
echo "Configuration staged. Reboot to activate it, then run check or apply again."
