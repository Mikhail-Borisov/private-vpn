# Russian destinations over WAN on OpenWrt

This five-file profile sends Russian services directly through the ISP and other LAN Internet traffic through the VPN selected on the Flint 2. It targets the custom `routing-lists` loader on OpenWrt 25.12.6 with `pbr` 1.2.2, dnsmasq-full and AmneziaWG. The plain-text domain and country CIDR files can also be used independently.

```mermaid
flowchart LR
    LAN[LAN IPv4] --> Local{Local, reserved or tunnel endpoint?}
    Local -->|Yes| Normal[Normal routing]
    Local -->|No| Foreign{Explicit foreign service?}
    Foreign -->|Yes| VPN[Selected VPN]
    Foreign -->|No| RU{Russian DNS match or Russian IP?}
    RU -->|Yes| ISP[ISP]
    RU -->|No| VPN
```

## Lists

| File | How it is used |
| --- | --- |
| [WAN domains](lists/wan-russian-domains.txt) | Each ASCII suffix matches the domain itself and its subdomains. Covers `.ru`, `.рф`, the legacy `.su`, `.moscow`, `.москва`, `.tatar` and the `.yandex` brand, plus reviewed service names such as `vk.com`, `yastatic.net`, `2gis.com`, `sberbank.com` and `wbstatic.net`. |
| [WAN IPv4](lists/wan-russian-cidrs-v4.txt) | Destinations geolocated to Russia, including connections by IP. |
| [VPN overrides](lists/vpn-blocked-domains.txt) | Known foreign services that can have a Russian name or a local cache. For example, `google.ru` and `googlevideo.com` take precedence over both WAN sets. The filename comes from the loader. |
| [General VPN domains](lists/vpn-services-domains.txt) | The loader requires a nonempty file. The reserved `unused.invalid` satisfies that check. |
| [VPN IPv4 fallback](lists/vpn-cidrs-v4.txt) | The final set covers every IPv4 destination accepted by the loader. Earlier rules handle Russian traffic. This gives new sites, direct-IP apps, UDP and torrent peers a VPN default while preserving the main WAN route used by the tunnel itself. |
| [WAN IPv6](wan-russian-cidrs-v6.txt) | Separate dual-stack reference. The installed loader and AWG peer handle IPv4 only. LAN IPv6 and AAAA responses are disabled. A dual-stack rollout also needs IPv6 forwarding through the tunnel, IPv6 DNS sets and a VPN default for unmatched IPv6. |

The 506 ISP suffixes combine V2Fly's Russian category with the Bank of Russia's website register, application service lists and operator documentation. They include bank login and payment sites, media hosts and mobile app dependencies under international domains. On shared infrastructure the profile can match a specific service, such as Alfa-Bank's `alfabank.gcdn.co`. Google identifies `google.ru` as one of its search domains and uses ISP caches for some YouTube and Play content. [Russian coverage audit and sources](../RUSSIAN-COVERAGE.md) · [V2Fly domain source](https://github.com/v2fly/domain-list-community/blob/20261130115121/data/category-ru) · [Source license](LICENSE.v2fly) · [Google domains](https://www.google.com/supported_domains) · [Google edge caches](https://peering.google.com/static/js/site/modules/pages/infrastructure.html)

The profile also keeps Habr's site, team and image host on the same ISP path. Habr has both a Russian and a Cypriot entity. This choice gives its Russian audience a consistent egress, including for images hosted abroad. Some articles are restricted when accessed with a Russian IP. [Habr contacts](https://habr.com/ru/about/) · [Habr image hosting](https://habr.com/ru/feedback/) · [Upstream routing discussion](https://github.com/v2fly/domain-list-community/pull/3087)

The CIDR source is the daily PDDL-licensed `server-country` dataset from sapics. It uses routing records and operator geofeeds to estimate server location. Run `bash refresh-cidrs.sh` on Ubuntu to download both tables, verify their SHA-256 checksums, and extract exactly the address space labeled `RU`. [Dataset and methodology](https://github.com/sapics/ip-location-db) · [Input checksums](CIDR-SOURCES.sha256)

### What determines the path

Clients must use the Flint's DNS resolver for domain rules to work. dnsmasq learns IPs from DNS answers. An app using private DNS or a cached answer gets the IP-based decision until the router learns the name. Two services sharing an IP can take the same path even when their names differ. A foreign service on a Russian IP can go direct, and an unlisted Russian service hosted abroad can use the VPN. The legacy `.su` suffix also covers sites outside Russia. [dnsmasq nft sets](https://thekelleys.org.uk/dnsmasq/docs/dnsmasq-man.html)

The policy covers traffic forwarded from the Flint LAN while a VPN profile and pbr are active. The router's own SmartDNS currently queries upstreams over both WAN and VPN. Selecting `vpn use off` sends Internet traffic over WAN.

## Validate on the Flint

From this directory on a workstation with Bash, GNU timeout and a working router SSH alias, run the following. In Git Bash on Windows, use `export PATH=/c/Windows/System32/OpenSSH:$PATH` if the alias uses the Windows SSH agent.

```bash
router=flint  # Set this to the workstation's SSH alias for the router.
bash check-router.sh "$router"
```

The checker stages the five lists in router RAM and runs the installed validator, `dnsmasq --test` and `nft -c`. The dry run gives a temporary copy of the validator's single-label allowlist the six additional permissions in [extra-tlds.txt](extra-tlds.txt). The result reports how many existing DNS rules would be removed or reclassified. This is a complete replacement for the previous VPN whitelist profile. Review any local exceptions you want to carry across. Actual client egress and tunnel-failure behavior require a forwarding test after activation.

## Activate the validated profile

1. Save the current five lists and TLD permissions on the workstation. Keep the backup path for rollback.

   ```bash
   backup=$(mktemp -d "$HOME/flint-routing-backup.XXXXXXXX")
   ssh "$router" '(flock -n 9 || exit 1; tar -C /etc/pbr -cf - allowed-brand-tlds.txt lists) 9>/var/lock/vpn-profile.lock' > "$backup/original.tar"
   tar -tf "$backup/original.tar"
   cp extra-tlds.txt "$backup/"
   ```

2. Transfer the candidate into a fresh directory in router RAM.

   ```bash
   stage=$(ssh "$router" 'mktemp -d /tmp/ru-direct.XXXXXXXX')
   tar -cf - extra-tlds.txt lists | ssh "$router" "tar -xf - -C '$stage'"
   ```

3. Select a VPN profile and complete any pending recovery. Run this step during a maintenance window without concurrent profile or list edits. First extend the validator's permissions under the existing profile lock. This one-time change permits six additional suffixes in future list submissions. It takes effect independently of routing and is safe to retry. Then let the installed updater validate and apply all five lists under its own lock. **A changed update briefly interrupts LAN Internet and DNS and clears learned domain addresses.**

   ```bash
   ssh "$router" sh -s -- "$stage" <<'SH'
   set -eu
   cd "$1"
   tlds=/etc/pbr/allowed-brand-tlds.txt
   (
       flock -n 9 || { echo 'A VPN or list operation is running' >&2; exit 1; }
       case "$(uci -q get pbr.config.service_interface)" in awgbuild|sbvpn) ;; *) exit 1 ;; esac
       if [ -d /etc/vpn-profile/rollback ] || nft list table inet vpn_profile_guard >/dev/null 2>&1 ||
           nft list table inet routing_lists_guard >/dev/null 2>&1; then
           echo 'Complete router recovery before changing the profile' >&2
           exit 1
       fi
       LC_ALL=C sort -u "$tlds" extra-tlds.txt > approved
       if ! cmp -s approved "$tlds"; then
           cp -p "$tlds" "$tlds.new"
           cat approved > "$tlds.new"
           mv "$tlds.new" "$tlds"
       fi
   ) 9>/var/lock/vpn-profile.lock
   routing-lists apply "$PWD/lists"
   routing-lists ready
   rm -f approved extra-tlds.txt lists/*.txt
   rmdir lists
   cd /tmp && rmdir "$1"
   SH
   ```

4. From a client on the Flint LAN, use the router's DNS and start fresh connections. Open Yandex Internetometer and check that its IPv4 field shows the ISP address. For the VPN path, use the command below and compare the returned address with the VPN exit. It pins the destination to `1.1.1.1`, outside the Russian list. On the router, compare counters before and after with `nft list chain inet fw4 pbr_prerouting`. Expect `pbr_svc_ru` or `pbr_svc_ru_net` for the direct case and `pbr_svc_vpn_net` for the fallback. [Yandex Internetometer](https://yandex.ru/internet/) · [Cloudflare trace](https://one.one.one.one/cdn-cgi/trace)

   ```bash
   curl -4fsS --max-time 12 --resolve one.one.one.one:443:1.1.1.1 https://one.one.one.one/cdn-cgi/trace | sed -n 's/^ip=//p'
   ```

## Roll back

Restore the saved lists with the native updater. Under the profile lock, restore the original TLD permissions only if the active lists match the backup and the permissions still match this profile's additions. A concurrent edit stops that last step for review.

```bash
restore=$(ssh "$router" 'mktemp -d /tmp/ru-restore.XXXXXXXX')
ssh "$router" "tar -xf - -C '$restore'" < "$backup/original.tar"
ssh "$router" "cat > '$restore/extra-tlds.txt'" < "$backup/extra-tlds.txt"
ssh "$router" sh -s -- "$restore" <<'SH'
set -eu
cd "$1"
routing-lists apply "$PWD/lists"
routing-lists ready
tlds=/etc/pbr/allowed-brand-tlds.txt
(
    flock -n 9 || exit 1
    for file in lists/*.txt; do cmp "$file" "/etc/pbr/$file" || exit 1; done
    if ! cmp -s allowed-brand-tlds.txt "$tlds"; then
        LC_ALL=C sort -u allowed-brand-tlds.txt extra-tlds.txt > expected
        cmp expected "$tlds" || { echo 'Review subsequent TLD permission edits' >&2; exit 1; }
        cp -p allowed-brand-tlds.txt "$tlds.new"
        mv "$tlds.new" "$tlds"
    fi
) 9>/var/lock/vpn-profile.lock
rm -f expected allowed-brand-tlds.txt extra-tlds.txt lists/*.txt
rmdir lists
cd /tmp && rmdir "$1"
SH
```
