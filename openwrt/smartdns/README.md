# SmartDNS reply hook

This directory carries one downstream source [patch](patches/100-reply-hook.patch).
Keep the [version and archive digest](upstream.conf), patch and regression
tests together in a pull request. The baseline comes from the
[OpenWrt SmartDNS recipe](https://github.com/openwrt/packages/blob/openwrt-25.12/net/smartdns/Makefile).

**This build requires exactly one reply provider.** The
[nftables plugin](nftables/README.md) maintains timed sets from client
answers. The separate `tests/probe.c` fixture deliberately rejects replies
on a loopback listener. Never deploy the test fixture. Building these
components leaves the router configuration and installed packages untouched.

## OpenWrt packages

Use [build-apks.sh](build-apks.sh) on x86-64 Linux to build for OpenWrt
25.12.7, mediatek/filogic, `aarch64_cortex-a53`. Run as an ordinary user
with the [SDK build prerequisites](../../.github/workflows/smartdns.yml),
Git, Bash, curl, Python 3 and GNU binutils. Use a Linux filesystem for
temporary files. From the repository root run

```bash
set -euo pipefail
bash openwrt/smartdns/build-apks.sh "$PWD/out/smartdns"
(cd out/smartdns && sha256sum -c SHA256SUMS)
```

The output directory must be new. The script extracts a clean
[release SDK](https://downloads.openwrt.org/releases/25.12.7/targets/mediatek/filogic/)
and uses its pinned base commit for OpenSSL and zlib. The optional second
argument is a read-only directory of previously downloaded archives.
The script checks their hashes. Set `JOBS` to adjust the SDK build parallelism.
The [package recipe](Makefile) can also be used in an existing OpenWrt
build tree by copying this directory to `package/smartdns-hook`.

| APK | Installed file | Role |
|---|---|---|
| `smartdns-hook` | `/usr/sbin/smartdns-hook` | Patched resolver requiring one v1 provider |
| `smartdns-hook-nftables` | `/usr/lib/smartdns-hook/sdp.so` | Provider requiring the exact same host release and `kmod-nft-core` from the supported 6.12 or newer kernel line |

The SDK adds its normal APK bookkeeping. Neither package replaces stock
`smartdns`, installs an init service, enables a listener or writes UCI
defaults. The host has separate config, log, cache, data and PID paths.
Use an explicit config and the [provider policy](nftables/README.md) with
pre-created sets. Keep the pair together for upgrades and rollback.
Packaging alone does not update the Flint installer or its package pins.

Each standalone bundle contains two signed APKs, `smartdns-hook.pem` and
`SHA256SUMS`. A fresh disposable SDK key signs each build. Its private
half is discarded. Verify the bundle or public key fingerprint through
a trusted channel before relying on it. Use a temporary key directory
containing only the verified public key with `apk verify --keys-dir`.
The build never adds trust on a router.

The [APK checks](tests/check-apks.py) inspect the actual stripped binaries,
package contents, dynamic exports, default paths and dependencies. For
router qualification use a private root in RAM containing a copy of the
target's APK database, architecture, world and runtime libraries. Keep
APK offline, disable scripts and commit hooks, install both signed packages
in that root, and verify the installed file hashes. Run the two isolated
probes below with the installed host and provider, then remove both packages
and compare the package inventory with the original. Keep the live package
database, DNS cache and firewall outside the trial root.

## Provider contract

Build against the patched headers and return the upstream
`SMARTDNS_PLUGIN_API_VERSION`. Call
`smartdns_register_reply_hook_v1(plugin, callback)` once in `dns_plugin_init`
and return an error if registration fails. The versioned symbol leaves the
upstream operations structure intact.

1. The host checks for a single registered provider after all plugins
   initialize. It keeps that provider loaded until shutdown.
2. SmartDNS finalizes each client's DNS message, including fresh and stale
   cache hits and clients sharing a lookup. It calls the hook before transport
   dispatch. Background refreshes without a client skip the hook.
3. The callback borrows the request and read-only wire bytes for this call
   only. Calls can overlap. Bound all work, including lock waits. Never load
   or unload plugins from a callback.
4. Zero sends the candidate. Any other result requests a separate
   `SERVFAIL` for this client. SmartDNS never caches that replacement or
   passes it through the hook again. If finalization or encoding fails, the
   host suppresses the send. Resolver audit records describe the original
   result. The callback cannot confirm transport delivery.
5. Shutdown waits for callbacks before unloading the provider. Use a
   supervised restart to change providers.

## Rebuild and test

Use Linux with Bash, Git, GNU Make, a C compiler, OpenSSL development
headers, Go, nft, iproute2 and network namespace support. The nftables
tests require a kernel with explicit element expiration and batch-end
acknowledgements. From the repository root run

```bash
set -euo pipefail
cd openwrt/smartdns
build=$(mktemp -d)
source upstream.conf
bash prepare.sh "$build/source"
timeout 180 make -C "$build/source/src" -j2 NO_GIT_VER=1 VER="$SMARTDNS_VERSION"
cc -Wall -Wextra -Werror -I"$build/source/src/include" -shared -fPIC tests/probe.c -o "$build/probe.so"
make -C nftables OUT="$build" SMARTDNS_INCLUDE="$build/source/src/include" all tests
go build -o "$build/probe" tests/probe.go
go build -o "$build/nftprobe" tests/nftprobe.go
cd "$build"
for test in policy wire writer; do
  timeout -k 2s 20s "./$test-test"
done
sudo unshare -n bash -ec 'ip link set lo up
  exec timeout -k 5s 60s ./probe ./source/src/smartdns ./probe.so'
sudo unshare -n bash -ec 'ip link set lo up
  exec timeout -k 5s 60s ./nftprobe ./source/src/smartdns ./sdp.so ./kernel-test'
```

The probe starts private foreground processes, configuration, logs and cache
paths. It supplies the upstream and tests UDP and TCP clients. A nonzero exit
or timeout fails the run. Remove the disposable build directory after use.
For OpenWrt, cross-compile the C artifacts with matching target headers
and libraries and the probes with `CGO_ENABLED=0` and the target GOARCH.
Run each suite under a bounded timeout in a new disconnected network
namespace with only loopback. Keep live listeners and cache files untouched.

## Updating upstream

1. On a branch, select a release. Verify its archive digest independently,
   preferably against the corresponding OpenWrt package recipe. Update both
   values in `upstream.conf`.
2. Run `bash prepare.sh OUTPUT_DIR [ARCHIVE.tar.gz]` from this directory.
   Each invocation verifies the digest and extracts pristine sources.
   `git apply --check` must succeed before the patch is applied. An identical
   source tree is safe to reuse. Changed files or build products require a
   fresh directory.
3. If application fails, inspect the changed code in a disposable Git
   checkout of the new release. Port the hook manually and regenerate the
   patch against the clean release with
   `git diff -- src > /path/to/100-reply-hook.patch`. Keep the context
   checks enabled.
4. Even on a clean apply, inspect every path to transport dispatch, including
   new transports. Check request ownership, reply flags, shared buffers and
   plugin shutdown order. Run the host suite and target integration tests.
   Verify cache repair, expiry and kernel write failures before promotion.
5. Bump `PKG_RELEASE` in the package recipe when changing the packaged
   host or plugin without an upstream version change. Rebuild and retest
   both APKs. Refresh the SDK, archive hashes and target checks together
   when changing OpenWrt releases.
6. Review the pin, diff and test results together. Roll back the host,
   matching provider and configuration together. Retire the patch when
   upstream covers the full contract.

The [workflow](../../.github/workflows/smartdns.yml) verifies proposed
changes. It never updates the pin or deploys a build.
