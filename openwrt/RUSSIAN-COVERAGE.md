# Russian service coverage

The VPN-by-default profile combines Russian DNS suffixes with country IPv4 and IPv6 lists. It covers new sites under `.ru` and `.рф` automatically. Named exceptions cover Russian services hosted abroad. The ISP-by-default profile sends unmatched traffic directly and uses explicit service entries to give Russian destinations priority over general VPN rules. [VPN by default](ru-direct/README.md) · [ISP by default](isp-default/README.md)

## Domain coverage on November 30, 2026

The counts below are **distinct hostnames with an explicit ISP match**. Each name was checked against the three domain lists in each profile, using the longest suffix and the profile's priority for ties. One suffix can cover many hosts. An unmatched name can still use the ISP through a country CIDR or the ISP default.

| Published hostnames checked | VPN by default | ISP by default |
| --- | ---: | ---: |
| 1,202 selected Russian-facing destinations from the Bank of Russia register | 1,202 | 1,202 |
| 1,683 distinct names in a public catalog covering 15 sectors, including payments, government, retail, transport and streaming | 1,676 | 1,671 |

The Bank of Russia's **November 2** register covers 340 credit institutions and includes links to social profiles and app stores. The audit extracted 1,221 distinct valid hosts from the website column, converted Cyrillic names to their ASCII DNS form, and discarded two malformed entries. The 1,202 include domestic bank sites, services they link to and Russia-specific branches such as `ru.ccb.com`. A register entry establishes the institution's published link. Some entries are historical aliases. [Bank of Russia register](https://www.cbr.ru/banking_sector/credit/cowebsites/) · [IANA top-level domains](https://data.iana.org/TLD/tlds-alpha-by-domain.txt)

The 19 hosts outside the bank selection comprise 12 links to Apple, Google Play, YouTube, Telegram, X, LinkedIn and Pinterest, plus seven international or unconfirmed destinations across banking and payments. Those seven are `autobahn.db.com`, `www.bk.mufg.jp`, `www.ccb.cn`, `www.mizuhogroup.com`, `www.ubs.com`, `vtb.bank.in` and `granat.az`.

For the sector cross-check, the audit read the `domains` arrays in all 15 catalog files and deduplicated the hostnames. Seven in that catalog have no explicit ISP match in the VPN-by-default profile. They are the shared `storage.yandexcloud.net` endpoint, four Yandex Cloud tenant names with limited attribution, AliExpress's `ae04.alicdn.com`, and `ymetrica1.com`. The ISP-by-default profile inherits the router's broad Yandex Cloud rule and its explicit VPN rules for `habr.com` and `aliexpress.ru`. [Pinned sector catalog](https://github.com/kyoresuas/ru-direct/tree/ad7cca340748ce21333334ffb7923c2322ade6a4/config/services) · [Catalog license](LICENSE.ru-direct-catalog) · [Yandex Object Storage addressing](https://yandex.cloud/en/docs/storage/concepts/bucket)

Operator documentation supplies names outside the country suffixes, including `2gis.dev` for 2GIS, `jespo.co` for MTS Link Boards, `sentry.mvk.com` for Mail sign-in and `1cfresh.com` for 1C. HeadHunter also publishes links on `set.ki`. [2GIS](https://docs.2gis.com/en/citylens/administrator/export/reference) · [MTS Link](https://help.mts-link.ru/article/19317/) · [Mail](https://help.mail.ru/mail/login/password/) · [1C](https://www.1cfresh.com/about) · [HeadHunter](https://hh.ru/article/33882)

On shared CDNs, the VPN-by-default list uses service-specific names. Examples include `alfabank.gcdn.co` and the Kinopoisk smart-TV configuration hosts on Akamai and Amazon S3. In a November 30 public DNS check, both the A and AAAA answers for Alfa-Bank's host fell outside the Russian country lists. DNS answers vary by resolver and location. [Alfa-Bank document](https://alfabank.st/alfaforms/ca/dd/alfaforms/memo_grace_period.pdf) · [V2Fly Kinopoisk entries](https://github.com/v2fly/domain-list-community/blob/20261130115121/data/kinopoisk) · [V2Fly license](ru-direct/LICENSE.v2fly)

## Address coverage

The VPN-by-default profile covers the exact union of all `RU` networks in the November 30 sapics `server-country` snapshot, **11,829 IPv4 and 4,400 IPv6 prefixes**. The audit verified both upstream checksums and compared both complete address sets with the committed files. This is a server-location estimate. A Russian bank or media service can use an overseas CDN, and a Russian hosting network can serve foreign sites. [Dataset and methodology](https://github.com/sapics/ip-location-db) · [CIDR refresh](ru-direct/refresh-cidrs.sh)

The ISP-by-default profile has **125 IPv4 and 15 IPv6 service prefixes**. The audit checked the following operator ranges against both the ISP profile and the country lists.

| Service | Networks used for the ISP exceptions |
| --- | --- |
| Yandex | All 15 published IPv4 ranges and its published IPv6 range are covered, including `90.156.176.0/20`. [Yandex network list](https://yandex.ru/ips) |
| MTS Link and SaluteJazz | MTS Link's two published platform networks and help-center IP, plus SaluteJazz's outbound SIP, STUN and media addresses. SaluteJazz publishes a separate, daily-changing CDN node list. Its named CDN endpoints match `salutejazz.ru`. [MTS Link requirements](https://help.mts-link.ru/article/19829/) · [SaluteJazz network table](https://developers.sber.ru/docs/ru/jazz/administration/network-requirements) |
| Alfa-Bank and T-Bank IPv4 | Alfa's `217.12.98.0/24` is registered for internet banking. T-Bank's `91.194.226.0/23` is registered as `TCSBANK-NET`. Both appeared in the banks' origin announcements. [Alfa-Bank registration](https://rest.db.ripe.net/search.json?query-string=217.12.98.1&type-filter=inetnum&flags=no-referenced) · [T-Bank registration](https://rest.db.ripe.net/search.json?query-string=91.194.226.1&type-filter=inetnum&flags=no-referenced) |
| Sberbank and Alfa-Bank IPv6 | The November 30 00:00 UTC RIPE RIS snapshot shows Sberbank AS35237 originating `2a07:a600::/29` and Alfa-Bank AS15632 originating `2a00:4c00:3::/48`. [Sberbank routes](https://stat.ripe.net/data/ris-prefixes/data.json?resource=AS35237&query_time=2026-11-30T00:00:00&list_prefixes=true&types=o&noise=filter&af=v6) · [Alfa-Bank routes](https://stat.ripe.net/data/ris-prefixes/data.json?resource=AS15632&query_time=2026-11-30T00:00:00&list_prefixes=true&types=o&noise=filter&af=v6) |

New Russian services hosted abroad can use the VPN until their domains are identified. DNS-based rules require the router to see the lookup, and unrelated services on a shared IP can take the same route. The Flint's current routing policy processes IPv4. [Profile behavior](ru-direct/README.md#what-determines-the-path)
