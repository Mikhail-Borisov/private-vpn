# Private VPN

VPS deployment and configuration automation for a personal VPS.

## Server

- **IP**: 84.252.134.91
- **Domains**: none
- **SSH alias**: `ssh ya` (port 41991)
- **OS**: assumed Ubuntu 24.04

## Architecture

```
Home devices → Keenetic router (sing-box TUN or XKeen/Xray client)
  → VPS1 (Xray VLESS+TCP+Vision+Reality)
    ├─ whitelisted domains → AWG tunnel → Netherlands exit → Internet
    └─ everything else    → WARP SOCKS5 → Cloudflare Moscow IP (probe protection)
```

- **Transport**: Xray VLESS + TCP + Vision + Reality
- **AWG exit**: AmneziaWG 2.0 tunnel to Netherlands (Amnezia Premium), with QUIC decoy I-packets
- **WARP fallback**: Cloudflare WARP in SOCKS5 proxy mode — default outbound to hide VPS IP from probes
- **Whitelist**: `config/whitelist.txt` — domains routed through AWG; everything else goes through WARP
- **AWG config**: `config/awg.conf` (gitignored) — copy from Amnezia Premium, see `config/awg.conf.example`
- **Threat model**: government-level DPI with IP whitelisting; traffic must look like legitimate HTTPS to a whitelisted Russian service
- **Reality camouflage target**: `sberbank.ru` (Sberbank, Russia's largest bank)
  - TLS 1.3 confirmed, cert CN=sberbank.ru (HARICA DV TLS RSA)
  - Sberbank hosted on Yandex Cloud at 84.252.149.x — same /20 (84.252.128.0/20) as VPS1
  - Serves own cert regardless of SNI (correct, wrong, or missing)
- **VPS1 ASN**: AS200350 (Yandex.Cloud LLC), prefix 84.252.128.0/20
- **Second hop**: Amnezia WireGuard subscription endpoint (to be set up later)
- **Router**: Keenetic KN-1012 (Giga), KeeneticOS 5.0.x, Entware installed via USB
  - **sing-box TUN** (primary): handles TCP+UDP via TUN interface, no kernel TPROXY needed
  - **XKeen** (fallback): Xray client, TCP-only (iptables REDIRECT, no xt_TPROXY for UDP)
  - Split tunneling (only selected traffic through VPN)
- **Mobile (iOS)**: 2x iPhones with Shadowrocket
- **Client UUIDs**: separate per device (router + 2 iPhones = 3)
- **No management panel** — raw Xray configs managed via scripts; QR codes generated from share link strings
### Split tunneling strategy

Whitelist-only routing across all layers (default is DIRECT, not PROXY):

```
iPhone 1 (Russian apps): no VPN
iPhone 2 (foreign apps): Shadowrocket, whitelisted domains → tunnel, rest direct

Home SSID 1 (trusted devices): sing-box TUN (or XKeen), whitelisted domains → tunnel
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

- Mobile networks in central Moscow use IP whitelisting — only connections to approved IPs are allowed
- VPS1 IP (84.252.134.91) shares a /20 with sberbank.ru — likely whitelisted
- Cloudflare fronting is not viable (Cloudflare IPs not in whitelist)

### Camouflage research findings

- Yandex's own services (yandex.ru, market.yandex.ru, etc.) resolve to legacy ranges (5.255.x.x, 77.88.x.x, 87.250.x.x), NOT Yandex Cloud
- Sberbank (`sberbank.ru`) hosted on Yandex Cloud at 84.252.149.x — same /20 as VPS1
- ads.x5.ru moved off Yandex Cloud to X5's own IP space (91.206.100.x) as of 2026-03-17

### Reference target profile (sberbank.ru on YC: 84.252.149.206)

Observed 2026-03-17. Our VPS1 should match this profile externally.

- **Open ports**: 443 (HTTPS)
- **Closed**: 22, 53, 80, 8080, 8443
- **SSH**: not exposed (VPS1 uses port 41991, invisible to standard scans)
- **TLS**: 1.3, cipher TLS_AES_128_GCM_SHA256, cert CN=sberbank.ru (HARICA DV TLS RSA)
- **TLS SNI handling**: serves sberbank.ru cert regardless of SNI
- **ICMP**: no reply

## Conventions

- All scripts must be idempotent — safe to re-run without side effects.
- Scripts are Bash, targeting Ubuntu 24.04.
- Use `set -euo pipefail` in all scripts.
- Use [Conventional Commits](https://www.conventionalcommits.org/) for commit messages.
