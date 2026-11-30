#!/bin/sh
# Run as root on a disposable OpenWrt guest with the stock Flint filesystem at /rom.
set -euo pipefail
umask 077
helper=$(dirname "$0")/../state.uc
[ -f /rom/usr/lib/ucode/digest.so ] || { echo 'Stock Flint /rom is required.' >&2; exit 1; }
work=$(mktemp -d /tmp/flint2-state-test.XXXXXX)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
mkdir "$work/root"
cp -a /rom/. "$work/root/"
cp "$helper" "$work/root/tmp/state.uc"

chroot "$work/root" /bin/sh -eu <<'GUEST'
set -o pipefail
expect() {
	expected=$1
	shift
	actual=0
	"$@" >/tmp/result 2>&1 || actual=$?
	if [ "$actual" -ne "$expected" ]; then
		cat /tmp/result >&2
		echo "Expected exit $expected, got $actual for $*" >&2
		exit 1
	fi
}
check() { ucode /tmp/state.uc check /tmp/state.json; }
mkdir -p /etc/test-private /etc/smartdns/cache /etc/uci-defaults /tmp/tree
chmod 0700 /etc/test-private /etc/smartdns/cache
chown 65534:65534 /etc/smartdns/cache
echo 'synthetic account secret' >/etc/test-private/profile
chmod 0600 /etc/test-private/profile
ln -s /etc/test-private/profile /etc/test-link
echo 'cached answer' >/etc/smartdns/cache/smartdns.cache
echo 'root:x:0:0:fixture:/root:/bin/sh' >/etc/passwd
echo 'root:fixture:0:0:99999:7:::' >/etc/shadow
printf '%s\n' /etc/test-private/profile /etc/test-link /etc/passwd /etc/shadow \
	/etc/test-private/profile /etc/smartdns/cache/smartdns.cache >/tmp/include
ucode /tmp/state.uc prepare /tmp/include /tmp/tree >/tmp/leaves
[ "$(wc -l </tmp/leaves)" -eq 4 ]
tar -C / -cf - -T /tmp/leaves | tar -C /tmp/tree -xf -
[ ! -e /tmp/tree/etc/smartdns/cache/smartdns.cache ]
ucode /tmp/state.uc describe /tmp/tree >/tmp/state.json
ucode /tmp/state.uc describe /tmp/tree >/tmp/repeat.json
cmp /tmp/state.json /tmp/repeat.json
check

# Preinit appends local accounts absent from the capture.
echo 'extra:x:42:42:local:/tmp:/bin/sh' >>/etc/passwd
echo 'extra:!:0:0:99999:7:::' >>/etc/shadow
check
echo 'root:!:0:0:99999:7:::' >>/etc/shadow
expect 1 check
grep -Fxq 'Changed /etc/shadow' /tmp/result
cp /tmp/tree/etc/shadow /etc/shadow

echo 'modified' >>/etc/test-private/profile
chmod 0755 /etc/test-private
chown 0:0 /etc/smartdns/cache
rm /etc/test-link
ln -s /etc/hosts /etc/test-link
expect 1 check
for path in /etc/test-private/profile /etc/test-private /etc/smartdns/cache /etc/test-link; do
	grep -Fxq "Changed $path" /tmp/result
done

mv /etc/test-private /etc/real-dir
ln -s real-dir /etc/test-private
expect 2 check
grep -Fq 'Conflicting file type at /etc/test-private' /tmp/result
mkdir /tmp/empty
expect 2 ucode /tmp/state.uc prepare /tmp/include /tmp/empty
printf '%s\n' /etc/../shadow >/tmp/unsafe
expect 2 ucode /tmp/state.uc prepare /tmp/unsafe /tmp/empty
echo 'State capture, repeat, drift and path checks passed.'
GUEST
