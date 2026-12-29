"""Check the signed OpenWrt pair, including symbols left after SDK stripping."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile


def output(*args):
    return subprocess.check_output(args, text=True, timeout=30)


def require(ok, message):
    if not ok:
        raise SystemExit(message)


apk, keys, version = sys.argv[1:]
host = "smartdns-hook"
provider = "smartdns-hook-nftables"
paths = {host: "usr/sbin/smartdns-hook", provider: "usr/lib/smartdns-hook/sdp.so"}
files = sorted(Path.cwd().glob("*.apk"))
require(len(files) == 2, "expected exactly two packages")
packages = {}
for file in files:
    manifest = json.loads(output(apk, "adbdump", "--format", "json", file))
    info = manifest["info"]
    name = info["name"]
    require(name in paths and name not in packages, f"unexpected package {name}")
    require(info["arch"] == "aarch64_cortex-a53", f"wrong architecture in {file}")
    require(info["version"].startswith(version + "-r"), f"wrong version in {file}")
    require(file.name == f'{name}-{info["version"]}.apk', f"wrong filename {file}")
    payload = {f'{d["name"]}/{f["name"]}' for d in manifest["paths"] for f in d.get("files", [])}
    require(payload == {paths[name], f"lib/apk/packages/{name}.list"}, f"unexpected payload {payload}")
    packages[name] = info

release = packages[host]["version"]
require(packages[provider]["version"] == release, "host and provider releases differ")
require({"libopenssl3", "zlib", "libc", "libgcc1"} <= set(packages[host]["depends"]),
        "missing host runtime dependency")
require({f"{host}={release}", "kmod-nft-core>=6.12", "libc", "libgcc1"}
        <= set(packages[provider]["depends"]), "missing provider runtime dependency")

with tempfile.TemporaryDirectory() as root:
    output(apk, "extract", "--keys-dir", keys, "--no-chown", "--destination", root, *files)
    for name, path in paths.items():
        binary = Path(root, path)
        require(binary.stat().st_mode & 0o7777 == 0o755, f"unsafe mode for {path}")
        # sstrip removes section headers. Use the dynamic segment directly.
        table = output("readelf", "-sDW", binary).splitlines()
        exports = {line.split()[-1] for line in table if "GLOBAL" in line and " UND " not in line}
        dynamic = output("readelf", "-dW", binary)
        require("RPATH" not in dynamic and "RUNPATH" not in dynamic, f"unexpected search path in {path}")
        if name == host:
            require("smartdns_register_reply_hook_v1" in exports, "missing host API")
            defaults = set(output("strings", binary).splitlines())
            require({"/etc/smartdns-hook/smartdns.conf", "/var/run/smartdns-hook.pid",
                     "/var/cache/smartdns-hook/smartdns.cache", "/usr/lib/smartdns-hook"}
                    <= defaults, "missing private host defaults")
        else:
            require({"dns_plugin_init", "dns_plugin_exit", "dns_plugin_api_version"}
                    <= exports, "incomplete provider API")
            require(any(" UND " in line and line.endswith(" smartdns_register_reply_hook_v1")
                        for line in table), "wrong host API dependency")
print(f"Verified SmartDNS {release} host and nftables APKs")
