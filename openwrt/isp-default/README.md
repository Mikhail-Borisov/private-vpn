# ISP by default on the Flint 2

The Flint sends ordinary LAN IPv4 traffic through its WAN uplink. Listed VPN destinations use the selected tunnel. This profile captures the five files installed in `/etc/pbr/lists/` on **2026-11-30**, when AmneziaWG (`awgbuild`) was selected. The other profile in this repo uses [VPN by default](../ru-direct/README.md).

## Routing order

The Flint checks forwarded LAN traffic in this order. WAN is the Flint's ordinary uplink. Its upstream router can apply its own policies.

| Destination | Route | Entries in snapshot |
| --- | --- | ---: |
| Local networks and the Build AmneziaWG endpoint | Normal local or WAN route | |
| [Blocked domains](lists/vpn-blocked-domains.txt) | Selected VPN | 1,064 |
| [Russian service domains](lists/wan-russian-domains.txt), including `gosuslugi.ru` and `vk.com` | WAN | 1,860 |
| [Russian service IPv4 ranges](lists/wan-russian-cidrs-v4.txt) | WAN | 109 |
| [Other VPN service domains](lists/vpn-services-domains.txt), including `github.com` and `youtube.com` | Selected VPN | 7,648 |
| [VPN IPv4 ranges](lists/vpn-cidrs-v4.txt) | Selected VPN | 1,645 |
| Everything else | WAN | |

CIDR rules match destination addresses directly. Domain entries cover the name and its subdomains. The Flint's dnsmasq learns addresses when clients use its DNS. A client with a cached answer or private DNS can miss a domain rule, and two services sharing an address can take the same route. LAN IPv6 was disabled on the captured setup. Selecting `vpn use off` also sends the listed VPN destinations over WAN.

## Check the profile

These commands target a Flint with the existing `routing-lists` updater, its `pbr` service-list include and dnsmasq-full. The snapshot came from OpenWrt 25.12.6 with `pbr` 1.2.2. The router's own guides are `/etc/pbr/README.md` and `/etc/pbr/LIST-UPDATES.md`.

Run the examples from this directory in Bash with GNU `timeout`, `sha256sum`, `tar` and a working SSH alias. In Git Bash, use `export PATH=/c/Windows/System32/OpenSSH:$PATH` if the alias uses the Windows SSH agent.

```bash
router=391
bash profile.sh check "$router"
```

The helper stages the five files in router RAM, verifies the [snapshot checksums](lists.sha256) and runs the installed `routing-lists check`, including dnsmasq and nftables validation. `Changed=0` means the normalized lists and generated DNS rules already match the installed configuration. To compare the **installed files byte for byte** with this snapshot, run the following from the same directory.

```bash
ssh "$router" 'cd /etc/pbr && sha256sum -c -' < lists.sha256
```

## Apply or restore

1. Save the currently installed lists before replacing them. The router is the source of truth and later edits can differ from this dated snapshot. The export takes the same lock used by the router's list and VPN utilities.

   ```bash
   backup=$(mktemp -d "$HOME/flint-lists.XXXXXXXX")
   (
       set -euo pipefail
       timeout --kill-after=5s 45s ssh -T -o BatchMode=yes -o ConnectTimeout=8 "$router" \
           '(flock -n 9 || exit 1; cd /etc/pbr && tar -cf - lists/vpn-blocked-domains.txt lists/wan-russian-domains.txt lists/wan-russian-cidrs-v4.txt lists/vpn-services-domains.txt lists/vpn-cidrs-v4.txt) 9>/var/lock/vpn-profile.lock' |
           tar -xf - -C "$backup"
       cd "$backup"
       sha256sum --text lists/*.txt > lists.sha256
       sha256sum -c lists.sha256
   )
   ```

2. After the backup and profile check succeed, apply the snapshot. **A changed update briefly interrupts LAN Internet and DNS.** Changing domain rules also clears learned addresses. Clients may need to refresh their DNS. The native updater preserves the selected VPN and checks readiness. Applying identical lists skips service reloads.

   ```bash
   bash profile.sh apply "$router"
   ```

3. To restore the lists you saved in step 1, pass the backup directory to the same helper.

   ```bash
   bash profile.sh check "$router" "$backup" && bash profile.sh apply "$router" "$backup"
   ```

Both operations use the Flint's installed TLD permissions. If switching back from the VPN-by-default profile, its additional permissions can coexist with these lists. Its [rollback guide](../ru-direct/README.md#roll-back) also covers restoring a previously saved permission file.

If SSH disconnects during an apply, reconnect and run the helper's `check` against the intended profile, followed by `ssh "$router" 'vpn status && routing-lists ready'`. If the checker reports a busy lock, wait for the running list update or VPN switch to finish. `Changed=0` and successful readiness confirm the intended lists are active. Follow `/etc/pbr/LIST-UPDATES.md` for recovery if a forwarding guard remains.
