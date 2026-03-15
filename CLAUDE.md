# Private VPN

VPS deployment and configuration automation for a personal VPS.

## Server

- **IP**: 158.160.212.108
- **Domains**: betman.tech, www.betman.tech
- **SSH alias**: `ssh ya`
- **OS**: assumed Ubuntu 24.04

## Architecture

```
Home devices → Keenetic router (XKeen/Xray client)
  → VPS1 (Xray VLESS+Reality, relay)
    → VPS2 (Amnezia WireGuard, exit node) [future]
      → Internet
```

- **Protocol**: Xray with VLESS+XTLS-Reality
- **Threat model**: government-level DPI with IP whitelisting; traffic must look like legitimate HTTPS to a whitelisted Russian service
- **Reality camouflage target**: `ads.x5.ru` (X5 Retail Group ad platform)
  - TLS 1.3 + H2 confirmed
  - X5 genuinely hosts on Yandex Cloud (confirmed on 51.250.94.121) — same ASN AS200350 as VPS1
  - Major retailer, definitely whitelisted
- **Backup camouflage target**: `www.yandex.ru`
  - TLS 1.3 + H2 confirmed
  - Yandex Cloud is Yandex's own platform, so the association is natural
  - Resolves to legacy ranges (not YC), so slightly less plausible but still defensible
- **VPS1 ASN**: AS200350 (Yandex.Cloud LLC), prefix 158.160.0.0/16
- **Second hop**: Amnezia WireGuard subscription endpoint (to be set up later)
- **Router**: Keenetic with Entware + XKeen for transparent whole-home Xray routing
- **Mobile (iOS)**: Shadowrocket client
- **No management panel** — raw Xray configs managed via scripts; QR codes generated from share link strings

### ISP constraints

- ISP uses IP whitelisting — only connections to approved IPs are allowed
- VPS1 IP (158.160.212.108) is assumed to be in the whitelist
- Cloudflare fronting is not viable (Cloudflare IPs not in whitelist)

### Camouflage research findings

- Yandex's own services (yandex.ru, market.yandex.ru, etc.) resolve to legacy ranges (5.255.x.x, 77.88.x.x, 87.250.x.x), NOT Yandex Cloud
- X5 Retail (`ads.x5.ru`) confirmed running on Yandex Cloud (51.250.94.121), making it a plausible camouflage target for any Yandex Cloud IP
- VPN provider whitelist reference: `https://gitverse.ru/api/repos/cid-uskoritel/cid-white/raw/branch/master/whitelist.txt`

## Conventions

- All scripts must be idempotent — safe to re-run without side effects.
- Scripts are Bash, targeting Ubuntu 24.04.
- Use `set -euo pipefail` in all scripts.
