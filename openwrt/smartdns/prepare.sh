#!/usr/bin/env bash
set -euo pipefail

if (( $# < 1 || $# > 2 )) || [[ -z $1 ]]; then
    echo "Usage: $0 OUTPUT_DIR [ARCHIVE.tar.gz]" >&2
    exit 2
fi

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
# shellcheck source=upstream.conf
source "$here/upstream.conf"
patch="$here/patches/100-reply-hook.patch"
output=${1%/}
if [[ -z $output || -L $output ]]; then
    echo "Expected a source directory, got $1" >&2
    exit 2
fi

mkdir -p -- "$(dirname -- "$output")"
work=$(mktemp -d -- "$output.tmp.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
archive="$work/upstream.tar.gz"
if (( $# == 2 )); then
    cp -- "$2" "$archive"
else
    curl --fail --silent --show-error --location --max-time 120 \
        "https://codeload.github.com/smartdns/smartdns/tar.gz/refs/tags/Release$SMARTDNS_VERSION" \
        --output "$archive"
fi
(cd -- "$work" && printf '%s  upstream.tar.gz\n' "$SMARTDNS_SHA256" | sha256sum --check)

mkdir -- "$work/source"
tar -xzf "$archive" --strip-components=1 -C "$work/source"
(
    # Ignore any enclosing repository when preparing inside a checkout.
    cd -- "$work/source"
    GIT_CEILING_DIRECTORIES=$(cd .. && pwd -P)
    export GIT_CEILING_DIRECTORIES
    git apply --check "$patch"
    git apply "$patch"
)

# The upstream Makefile includes wildcard sources. Reject old build products
# and extra files as well as edits, even on a repeated invocation.
if [[ -d $output ]] && [[ -n $(find "$output" -mindepth 1 -maxdepth 1 -print -quit) ]]; then
    if ! diff --no-dereference -qr -- "$work/source" "$output"; then
        echo "Source differs in $output. Choose a fresh output directory." >&2
        exit 1
    fi
else
    mv -T -- "$work/source" "$output"
fi
