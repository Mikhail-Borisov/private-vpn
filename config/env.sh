# VPN deployment configuration.
# Sourced by provision.sh and deploy.sh.

# ── VPS ─────────────────────────────────────────────────────────────────────

VPS_SSH="ya"                     # SSH target for deployment (alias or user@host)
VPS_PUBLIC_IP="84.252.134.91"   # used in client share links
VPS_USER="mike"                  # non-root user created on the VPS
SSH_PORT=41991                   # non-standard to avoid probe fingerprinting

# ── Xray ────────────────────────────────────────────────────────────────────

XRAY_PORT=443
XRAY_VERSION=""                  # empty = latest stable
XRAY_CLIENTS=("391" "14" "Mikhail" "Alexandra" "Alexey" "Janna")

# ── Xray transport (TCP + Vision + Reality) ───────────────────────────────

REALITY_TARGET_DOMAIN="sberbank.ru"
REALITY_TARGET_PORT=443
REALITY_TLS_FINGERPRINT="chrome"

# ── AmneziaWG ───────────────────────────────────────────────────────────────
# Tunnel names — each must have a matching config/awg-{name}.conf file.
# Creates interfaces awg-{name} on the VPS.

AWG_TUNNELS=("fi")
AWG_BALANCER="leastPing"         # leastPing, leastLoad, or random

# ── Cloudflare WARP ─────────────────────────────────────────────────────────

WARP_SOCKS_PORT=40000
