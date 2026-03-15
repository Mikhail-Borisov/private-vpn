# Private VPN

VPS deployment and configuration automation for a personal VPS.

## Server

- **IP**: 158.160.212.108
- **Domains**: none (betman.tech DNS records removed)
- **SSH alias**: `ssh ya`
- **OS**: assumed Ubuntu 24.04

## Architecture

```
Home devices → Keenetic router (XKeen/Xray client)
  → VPS1 (Xray VLESS+XHTTP+Reality)
    ├─ whitelisted domains → AWG tunnel → Netherlands exit → Internet
    └─ everything else    → WARP SOCKS5 → Cloudflare Moscow IP (probe protection)
```

- **Transport**: Xray VLESS + XHTTP (stream-up mode) + Reality
- **AWG exit**: AmneziaWG 2.0 tunnel to Netherlands (Amnezia Premium), with QUIC decoy I-packets
- **WARP fallback**: Cloudflare WARP in SOCKS5 proxy mode — default outbound to hide VPS IP from probes
- **Whitelist**: `config/whitelist.txt` — domains routed through AWG; everything else goes through WARP
- **AWG config**: `config/awg.conf` (gitignored) — copy from Amnezia Premium, see `config/awg.conf.example`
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
- **Router**: Keenetic KN-1012 (Giga), KeeneticOS 5.0.x, Entware installed via USB
  - XKeen for Xray client
  - Split tunneling (only selected traffic through VPN)
- **Mobile (iOS)**: 2x iPhones with Shadowrocket
- **Client UUIDs**: separate per device (router + 2 iPhones = 3)
- **No management panel** — raw Xray configs managed via scripts; QR codes generated from share link strings
### Split tunneling strategy

Whitelist-only routing across all layers (default is DIRECT, not PROXY):

```
iPhone 1 (Russian apps): no VPN
iPhone 2 (foreign apps): Shadowrocket, whitelisted domains → tunnel, rest direct

Home SSID 1 (trusted devices): XKeen, whitelisted domains → tunnel
Home SSID 2 (Russian app devices): direct only, no tunnel

VPS1 (safety net): whitelisted foreign → AWG (NL), rest → WARP (Moscow Cloudflare IP)
```

**Why whitelist-only**: Russian apps (e.g. MAX messenger) probe blocked domains
(whatsapp.com) and IP-check services (whatismyipaddress.com) in the background.
If those probes succeed or return a datacenter IP, the app reports VPN usage.
Whitelist-only routing ensures probes go direct and fail naturally.

**Why device separation**: iOS does not support per-app VPN routing for third-party
apps. Domain-based rules can't distinguish which app makes a request, so a Russian
app probing a whitelisted domain would leak through the tunnel. Separate devices
(or SSIDs for home) is the only reliable isolation.

### ISP constraints

- ISP uses IP whitelisting — only connections to approved IPs are allowed
- VPS1 IP (158.160.212.108) is assumed to be in the whitelist
- Cloudflare fronting is not viable (Cloudflare IPs not in whitelist)

### Camouflage research findings

- Yandex's own services (yandex.ru, market.yandex.ru, etc.) resolve to legacy ranges (5.255.x.x, 77.88.x.x, 87.250.x.x), NOT Yandex Cloud
- X5 Retail (`ads.x5.ru`) confirmed running on Yandex Cloud (51.250.94.121), making it a plausible camouflage target for any Yandex Cloud IP
- VPN provider whitelist reference: `https://gitverse.ru/api/repos/cid-uskoritel/cid-white/raw/branch/master/whitelist.txt`

### Reference target profile (ads.x5.ru on YC: 51.250.94.121)

Observed 2026-03-15. Our VPS1 should match this profile externally.

- **Open ports**: 22 (SSH), 53 (DNS), 443 (HTTPS)
- **Closed**: 80, 8080, 8443
- **SSH banner**: `SSH-2.0-OpenSSH_9.6p1 Ubuntu-3ubuntu13.15` (VPS1 already matches)
- **TLS**: all versions (1.0–1.3), H2 via ALPN, Let's Encrypt cert for `ads.x5.ru`
- **TLS SNI handling**: serves same cert regardless of SNI (no SNI, wrong SNI, correct SNI)
- **HTTP**: nginx, 403 Forbidden (anti-bot page, 1295 bytes), headers: `X-SP-CRID`, `access-control-allow-origin: *`, `Keep-Alive: timeout=15`
- **ICMP**: responds (TTL=57)
- **Port 53**: resolves DNS queries (low priority to replicate)

## Conventions

- All scripts must be idempotent — safe to re-run without side effects.
- Scripts are Bash, targeting Ubuntu 24.04.
- Use `set -euo pipefail` in all scripts.
- Use [Conventional Commits](https://www.conventionalcommits.org/) for commit messages.
