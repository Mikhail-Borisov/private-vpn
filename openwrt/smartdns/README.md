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
5. Review the pin, diff and test results together. Roll back the host,
   matching provider and configuration together. Retire the patch when
   upstream covers the full contract.

The [workflow](../../.github/workflows/smartdns.yml) verifies proposed
changes. It never updates the pin or deploys a build.
