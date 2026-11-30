# ISP-by-default split tunneling

Unmatched Internet traffic uses the ISP. The lists select destinations for the VPN and give Russian service exceptions priority over general VPN matches. Each file contains one domain suffix or CIDR per line and can be imported into a routing engine that supports that format.

## Routing order

Keep local routes and the VPN endpoint reachable through their ordinary routes. For other destinations, use the first matching row.

| Priority | Destination | Route |
| ---: | --- | --- |
| 1 | [Blocked domains (1,064)](lists/vpn-blocked-domains.txt) | VPN |
| 2 | [Russian service domains (1,860)](lists/wan-russian-domains.txt), [IPv4 CIDRs (109)](lists/wan-russian-cidrs-v4.txt) or [IPv6 CIDRs (13)](lists/wan-russian-cidrs-v6.txt) | ISP |
| 3 | [Other VPN service domains (7,648)](lists/vpn-services-domains.txt), [IPv4 CIDRs (1,645)](lists/vpn-cidrs-v4.txt) or [IPv6 CIDRs (767)](lists/vpn-cidrs-v6.txt) | VPN |
| 4 | Any other Internet destination | ISP |

A domain suffix matches its apex and subdomains. For example, the ISP list includes `gosuslugi.ru` and `vk.com`, and the VPN list includes `github.com` and `youtube.com`. With DNS-based routing, use the longest matching suffix for an answer and the higher-priority list for an exact duplicate. The table then resolves destination IPs that match multiple sets.

CIDRs also cover direct connections by IP. A DNS-based policy learns addresses from lookups its resolver sees. Cached answers and private DNS can bypass domain-only matches. Unrelated sites on the same CDN address can take the same route.

## Snapshot and IPv6 coverage

The three domain files and two IPv4 CIDR files were copied byte for byte from the Flint 2 on **2026-11-30**. Its installed policy handles IPv4 only. The two IPv6 files are separately sourced reference lists for dual-stack use. Routing IPv6 through a VPN requires an IPv6-capable tunnel and IPv6 routing rules. DNS-based rules also need to process AAAA answers.

The IPv6 lists cover the following services and networks. Additional services in the domain lists can still match by name. Shared provider ranges can match customer-hosted sites as well.

| Route | IPv6 source and selection |
| --- | --- |
| ISP | Yandex's published IPv6 network. [Yandex IP ranges](https://yandex.ru/ips) |
| ISP | VK networks originated by AS47541 and AS47764. [RIPE RIS prefixes](https://stat.ripe.net/docs/data-api/api-endpoints/ris-prefixes) |
| VPN | Telegram's published IPv6 CIDRs and Cloudflare's `ipv6_cidrs`. [Telegram](https://core.telegram.org/resources/cidr.txt) · [Cloudflare](https://api.cloudflare.com/client/v4/ips) |
| VPN | GitHub's `web`, `git`, `api` and `pages` IPv6 entries. [GitHub Meta API](https://api.github.com/meta) |
| VPN | Global Google services, using the IPv6 address space in `goog.json` minus the customer ranges in `cloud.json`. [Google's method](https://docs.cloud.google.com/vpc/docs/configure-private-google-access#ip-addr-defaults) · [Google prefixes](https://www.gstatic.com/ipranges/goog.json) · [Google Cloud customer prefixes](https://www.gstatic.com/ipranges/cloud.json) |
| VPN | Amazon CloudFront edge ranges with `service=CLOUDFRONT` and `region=GLOBAL`. [CloudFront range selection](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/LocationsOfEdgeServers.html) · [AWS feed](https://ip-ranges.amazonaws.com/ip-ranges.json) |
| VPN | Microsoft 365 Worldwide `Optimize` endpoints for Exchange, Teams media and SharePoint (endpoint IDs 1, 11 and 31). [Microsoft endpoint data](https://learn.microsoft.com/en-us/microsoft-365/enterprise/urls-and-ip-address-ranges?view=o365-worldwide) |
| VPN | Networks originated by Netflix (AS2906), X (AS13414), Meta (AS32934), Fastly (AS54113) and TikTok (AS138699). [RIPE RIS prefixes](https://stat.ripe.net/docs/data-api/api-endpoints/ris-prefixes) |

Provider feeds were read on **2026-11-30**. For each ASN above, the IPv4 routes it originated on **2026-11-04** were covered by the saved IPv4 policy for that route. The IPv6 selection uses the **2026-11-30 00:00 UTC** RIPE RIS dump, with `types=o` and `noise=filter`. Overlapping and adjacent ranges were combined only where the address coverage stayed identical. [Example IPv4 scope check](https://stat.ripe.net/data/ris-prefixes/data.json?resource=AS47541&query_time=2026-11-04T00:00:00&list_prefixes=true&types=o&noise=filter&af=v4) · [Example IPv6 input](https://stat.ripe.net/data/ris-prefixes/data.json?resource=AS47541&query_time=2026-11-30T00:00:00&list_prefixes=true&types=o&noise=filter&af=v6)

To verify all seven files against the [SHA-256 manifest](lists.sha256), run `sha256sum -c lists.sha256` from this directory. The [VPN-by-default profile](../ru-direct/README.md) uses the opposite fallback for unmatched traffic.
