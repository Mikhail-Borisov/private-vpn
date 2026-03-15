# VPN deployment configuration.
# Sourced by provision.sh and deploy.sh.

# ── VPS ─────────────────────────────────────────────────────────────────────

VPS_SSH="ya"                     # SSH target for deployment (alias or user@host)
VPS_PUBLIC_IP="158.160.212.108"  # used in client share links
VPS_USER="mike"                  # non-root user created on the VPS

# ── Xray ────────────────────────────────────────────────────────────────────

XRAY_PORT=443
XRAY_VERSION=""                  # empty = latest stable
XRAY_CLIENTS=("391" "14" "Mikhail" "Alexandra" "Alexey" "Janna")

# ── Xray transport (XHTTP + Reality) ───────────────────────────────────────

XHTTP_PATH="/api/v1/health"
REALITY_TARGET_DOMAIN="ads.x5.ru"
REALITY_TARGET_PORT=443
REALITY_TLS_FINGERPRINT="chrome"

# ── AmneziaWG ───────────────────────────────────────────────────────────────
# Tunnel names — each must have a matching config/awg-{name}.conf file.
# Creates interfaces awg-{name} on the VPS.

AWG_TUNNELS=("nl" "fi")
AWG_BALANCER="leastPing"         # leastPing, leastLoad, or random

# ── Cloudflare WARP ─────────────────────────────────────────────────────────

WARP_SOCKS_PORT=40000
