#!/usr/bin/env bash
# Build a matched pair for the OpenWrt 25.12.7 mediatek/filogic target.
set -euo pipefail

if (( $# < 1 || $# > 2 )); then
    echo "Usage: $0 NEW_OUTPUT_DIR [DOWNLOAD_CACHE]" >&2
    exit 2
fi
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
# shellcheck source=upstream.conf
source "$here/upstream.conf"
if [[ -z $1 || -e $1 || -L $1 ]]; then
    echo "Expected a new output directory, got $1" >&2
    exit 2
fi
out=$(realpath -m -- "$1")
cache=
if (( $# == 2 )); then
    cache=$(cd -- "$2" && pwd -P)
fi
TMPDIR=$(realpath -- "${TMPDIR:-/tmp}")
export TMPDIR
work=$(mktemp -d "$TMPDIR/smartdns.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
cd "$work"
sdk=openwrt-sdk-25.12.7-mediatek-filogic_gcc-14.3.0_musl.Linux-x86_64.tar.zst
base=9b2171e9c4934faed2e074f9075c26686b55b505

fetch() {
    local name=$1 digest=$2 url=$3
    if [[ -n $cache && -f $cache/$name ]]; then
        cp -- "$cache/$name" "$name"
    else
        curl --fail --location --silent --show-error --retry 2 --retry-all-errors \
            --connect-timeout 15 --max-time 240 "$url" --output "$name"
    fi
    printf '%s  %s\n' "$digest" "$name" | sha256sum --check
}

fetch "$sdk" de190954b4beff475f1b1a4dcd076ad55612a66ab3db4e01abada876ef8348bb \
    "https://downloads.openwrt.org/releases/25.12.7/targets/mediatek/filogic/$sdk"
mkdir sdk
tar -C sdk --strip-components=1 -xf "$sdk"
grep -Fq "openwrt.git^$base" sdk/feeds.conf.default
fetch "openwrt-$base.tar.gz" 42641d5e983b8ed7c61f4063b16011348ed52d7ac926b3844410cb2c7ff47412 \
    "https://codeload.github.com/openwrt/openwrt/tar.gz/$base"
tar -C sdk --strip-components=1 -xzf "openwrt-$base.tar.gz" \
    "openwrt-$base/package/libs/openssl" "openwrt-$base/package/libs/zlib"

fetch "smartdns-Release$SMARTDNS_VERSION.tar.gz" "$SMARTDNS_SHA256" \
    "https://codeload.github.com/smartdns/smartdns/tar.gz/refs/tags/Release$SMARTDNS_VERSION"
mv "smartdns-Release$SMARTDNS_VERSION.tar.gz" sdk/dl/
# Check optional cache entries before the SDK sees them.
if [[ -n $cache ]]; then
    for library in openssl zlib; do
        recipe="sdk/package/libs/$library/Makefile"
        version=$(sed -n 's/^PKG_VERSION:=//p' "$recipe")
        hash=$(sed -n 's/^PKG_HASH:=//p' "$recipe")
        archive="$library-$version.tar.gz"
        if [[ $library == zlib ]]; then archive="$library-$version.tar.xz"; fi
        if [[ -f $cache/$archive ]]; then
            cp -- "$cache/$archive" sdk/dl/
            printf '%s  sdk/dl/%s\n' "$hash" "$archive" | sha256sum --check
        fi
    done
fi

cd sdk
mkdir package/smartdns-hook
cp -R "$here"/{Makefile,prepare.sh,upstream.conf,patches,nftables} package/smartdns-hook/
cat >.config <<'CONFIG'
# CONFIG_ALL is not set
# CONFIG_ALL_KMODS is not set
# CONFIG_ALL_NONSHARED is not set
CONFIG_USE_APK=y
CONFIG_SIGNED_PACKAGES=y
CONFIG_PACKAGE_smartdns-hook=m
CONFIG_PACKAGE_smartdns-hook-nftables=m
CONFIG
timeout -k 10 120 make defconfig
timeout -k 15 900 make -j"${JOBS:-4}" package/smartdns-hook/compile

# The SDK signs indexes. Sign fresh copies of these two standalone APKs
# with the disposable SDK key and verify them before publishing any files.
apk=$PWD/staging_dir/host/bin/apk
mkdir "$work"/{bundle,keys}
cp public-key.pem "$work/keys/"
cp bin/packages/aarch64_cortex-a53/base/smartdns-hook-*.apk "$work/bundle/"
cd "$work/bundle"
for package in ./*.apk; do
    "$apk" adbsign --allow-untrusted --reset-signatures --sign-key "$work/sdk/private-key.pem" "$package"
    "$apk" verify --keys-dir "$work/keys" "$package"
done
python3 "$here/tests/check-apks.py" "$apk" "$work/keys" "$SMARTDNS_VERSION"
cp "$work/keys/public-key.pem" smartdns-hook.pem
sha256sum ./*.apk smartdns-hook.pem > SHA256SUMS
# Only one build can claim this destination.
mkdir -p -- "$(dirname -- "$out")"
mkdir -- "$out"
cp ./*.apk smartdns-hook.pem SHA256SUMS "$out/"
