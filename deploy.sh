#!/usr/bin/env bash
# Upload config files to VPS and run provision.sh remotely.
# Usage: ./deploy.sh [ssh-host]   (overrides VPS_SSH from config/env.sh)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config/env.sh
source "$SCRIPT_DIR/config/env.sh"

VPS_SSH="${1:-$VPS_SSH}"
REMOTE_DIR="/tmp/vpn-provision"

echo "Deploying to $VPS_SSH ..."

# Stage files on VPS
ssh "$VPS_SSH" "mkdir -p $REMOTE_DIR/{config,scripts}"
scp -q \
  "$SCRIPT_DIR/scripts/provision.sh" \
  "$SCRIPT_DIR/scripts/gen-awg-ipackets.py" \
  "$VPS_SSH:$REMOTE_DIR/scripts/"
scp -q \
  "$SCRIPT_DIR/config/whitelist.txt" \
  "$SCRIPT_DIR/config/env.sh" \
  "$VPS_SSH:$REMOTE_DIR/config/"

if [[ -f "$SCRIPT_DIR/config/awg.conf" ]]; then
  scp -q "$SCRIPT_DIR/config/awg.conf" "$VPS_SSH:$REMOTE_DIR/config/"
else
  echo "WARNING: config/awg.conf not found — VPS must already have an AWG config"
fi

# Run provision
ssh -t "$VPS_SSH" "sudo bash $REMOTE_DIR/scripts/provision.sh"

# Cleanup staged files
ssh "$VPS_SSH" "rm -rf $REMOTE_DIR"

echo "Done."
