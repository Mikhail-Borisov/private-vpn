# Private VPN

Deployment and configuration automation for a personal VPS running
Xray VLESS + TCP + Vision + Reality, with split-tunneled exit through
AmneziaWG (Netherlands) and Cloudflare WARP (Moscow fallback).

## Traffic flow

```
Clients → VPS (Xray VLESS+TCP+Vision+Reality)
  ├─ whitelisted domains → AWG tunnel → Netherlands → Internet
  └─ everything else    → WARP SOCKS5 → Cloudflare Moscow IP
```

Whitelist-only routing: only domains/CIDRs listed in `config/whitelist.txt`
go through the AWG tunnel. Everything else exits via WARP to keep the VPS IP
hidden from probes.

## Split-tunneling lists

- [ISP by default](openwrt/isp-default/README.md) lists selected destinations for the VPN and Russian service exceptions for the ISP. Unmatched traffic uses the ISP. The profile includes domain suffixes and separate IPv4 and IPv6 CIDRs.
- [VPN by default](openwrt/ru-direct/README.md) sends Russian destinations through the ISP and other LAN Internet traffic through the VPN.

## Prerequisites

- Ubuntu 24.04 VPS with SSH access
- AmneziaWG config(s) from Amnezia Premium (see `config/awg.conf.example`)
- SSH alias configured (default: `ya`)

## Configuration

| File | Purpose |
|---|---|
| `config/env.sh` | VPS IP, SSH port, Xray clients, Reality target, AWG tunnels |
| `config/whitelist.txt` | Domains and CIDRs routed through AWG |
| `config/awg-*.conf` | AmneziaWG tunnel configs (gitignored) |

Copy your Amnezia Premium configs as `config/awg-<name>.conf` where `<name>`
matches an entry in `AWG_TUNNELS` in `config/env.sh`.

## Usage

### Deploy / provision VPS

```bash
./deploy.sh          # uses VPS_SSH from config/env.sh
./deploy.sh my-host  # override SSH target
```

Uploads configs and runs `scripts/provision.sh` on the VPS. Installs and
configures Xray, AmneziaWG, WARP, firewall, and fail2ban. Idempotent —
safe to re-run.

On first run the server generates Xray keys and per-client UUIDs, then
prints VLESS share links and QR codes for each client.

### Generate client configs

**sing-box** (Keenetic router, primary — handles TCP+UDP):

```bash
./scripts/gen-singbox-conf.sh                        # print to stdout
./scripts/gen-singbox-conf.sh singbox-out/config.json # write to file
```

**XKeen** (Keenetic router, fallback — TCP only):

```bash
./scripts/gen-xkeen-conf.sh              # print to stdout
./scripts/gen-xkeen-conf.sh xkeen-out/   # write to directory
```

**Shadowrocket** (iOS):

```bash
./scripts/gen-shadowrocket-conf.sh > shadowrocket.conf
```

Config generators fetch secrets from the VPS via SSH, so the server must
be provisioned first.
