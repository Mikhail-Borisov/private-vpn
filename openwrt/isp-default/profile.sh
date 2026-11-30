#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 || ( $1 != check && $1 != apply ) ]]; then
    echo "Usage: bash profile.sh {check|apply} SSH_ALIAS [PROFILE_DIRECTORY]" >&2
    exit 2
fi

cd -- "${3:-$(dirname -- "$0")}"
router=$2
ssh_options=(-o BatchMode=yes -o ConnectTimeout=8 -o ServerAliveInterval=5 -o ServerAliveCountMax=2)

upload=$(cat <<'SH'
set -eu
export LC_ALL=C
stage=$(mktemp -d /tmp/isp-default.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
trap 'exit 1' HUP INT TERM
cd "$stage"
tar -xf -
set -- lists/*.txt
[ "$#" -eq 5 ] || { echo 'Expected five routing lists.' >&2; exit 1; }
sha256sum "$@" > checksums
sort checksums > actual
sort lists.sha256 > expected
if ! cmp -s actual expected; then
    echo 'The SHA-256 manifest must match all five routing lists.' >&2
    exit 1
fi
printf '%s\n' "$stage"
trap - EXIT
SH
)

stage=$(
    tar -cf - lists.sha256 lists/vpn-blocked-domains.txt lists/wan-russian-domains.txt \
        lists/wan-russian-cidrs-v4.txt lists/vpn-services-domains.txt lists/vpn-cidrs-v4.txt |
        timeout --kill-after=5s 45s ssh -T "${ssh_options[@]}" -- "$router" "$upload"
)
[[ $stage =~ ^/tmp/isp-default\.[[:alnum:]]{8}$ ]] || { echo 'Unexpected staging path.' >&2; exit 1; }

cleanup() {
    timeout --kill-after=3s 15s ssh -nT "${ssh_options[@]}" -- "$router" "rm -rf $stage" ||
        echo "Could not clean up $stage on $router." >&2
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Give the native updater the controlling PTY directly. Its rollback must still
# be able to log after the SSH client disconnects.
status=0
timeout --kill-after=5s 240s ssh -ntt "${ssh_options[@]}" -- "$router" \
    "exec routing-lists $1 $stage/lists >$stage/result 2>&1" || status=$?

result="cat $stage/result"
if [[ $1 == apply && $status == 0 ]]; then
    result+=' && routing-lists ready'
fi
timeout --kill-after=5s 85s ssh -nT "${ssh_options[@]}" -- "$router" \
    "trap 'rm -rf $stage' EXIT; $result"
trap - EXIT
exit "$status"
