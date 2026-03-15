#!/usr/bin/env bash
# Provisions a fresh Ubuntu 24.04 VPS: creates a deploy user, hardens SSH,
# installs Docker, and configures the firewall.
# Run as root on the target VPS.
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
APT_CONF=(-o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")

DEPLOY_USER="mike"

# ── Preflight ─────────────────────────────────────────────────────────────────

if [[ $EUID -ne 0 ]]; then
  echo "ERROR: This script must be run as root."
  exit 1
fi

if [[ ! -f /root/.ssh/authorized_keys ]]; then
  echo "ERROR: /root/.ssh/authorized_keys not found."
  echo "       Set up SSH key auth for root before running this script —"
  echo "       disabling password auth without a key would lock you out."
  exit 1
fi

# ── System update ─────────────────────────────────────────────────────────────

apt-get update && apt-get upgrade -y "${APT_CONF[@]}"

# ── Unattended security upgrades ─────────────────────────────────────────────

apt-get install -y unattended-upgrades
cat > /etc/apt/apt.conf.d/20auto-upgrades << 'AUTOUPGRADE'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
AUTOUPGRADE
systemctl enable --now unattended-upgrades

# ── Deploy user ───────────────────────────────────────────────────────────────

if ! id "$DEPLOY_USER" &>/dev/null; then
  useradd -m -s /bin/bash "$DEPLOY_USER"
fi
usermod -aG sudo "$DEPLOY_USER"
echo "$DEPLOY_USER ALL=(ALL:ALL) NOPASSWD: ALL" > "/etc/sudoers.d/$DEPLOY_USER"
chmod 0440 "/etc/sudoers.d/$DEPLOY_USER"

mkdir -p "/home/$DEPLOY_USER/.ssh"
cp /root/.ssh/authorized_keys "/home/$DEPLOY_USER/.ssh/authorized_keys"
chown -R "$DEPLOY_USER:$DEPLOY_USER" "/home/$DEPLOY_USER/.ssh"
chmod 700 "/home/$DEPLOY_USER/.ssh"
chmod 600 "/home/$DEPLOY_USER/.ssh/authorized_keys"

# ── SSH hardening ─────────────────────────────────────────────────────────────

rm -f /etc/ssh/sshd_config.d/50-cloud-init.conf

printf 'PasswordAuthentication no\nPermitRootLogin no\n' \
  > /etc/ssh/sshd_config.d/90-hardening.conf

systemctl restart sshd

# ── Journald retention ───────────────────────────────────────────────────────

mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/retention.conf << 'JOURNAL'
[Journal]
SystemMaxUse=200M
MaxRetentionSec=30d
JOURNAL
systemctl restart systemd-journald

# ── Docker ────────────────────────────────────────────────────────────────────

if ! command -v docker &>/dev/null; then
  for pkg in docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc; do
    apt-get remove -y "$pkg" 2>/dev/null || true
  done

  apt-get install -y ca-certificates curl
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc

  echo \
    "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \
    $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}") stable" | \
    tee /etc/apt/sources.list.d/docker.list > /dev/null

  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable docker.service containerd.service
fi

usermod -aG docker "$DEPLOY_USER"

cat > /etc/docker/daemon.json << 'DAEMON'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "50m",
    "max-file": "3"
  }
}
DAEMON
systemctl restart docker

# ── Firewall (IPv4) ──────────────────────────────────────────────────────────

apt-get install -y iptables-persistent

iptables -F INPUT
iptables -P INPUT DROP
iptables -P FORWARD DROP
iptables -P OUTPUT ACCEPT

iptables -A INPUT -i lo -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT

iptables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m conntrack --ctstate ESTABLISHED -j ACCEPT
iptables -A INPUT -m conntrack --ctstate INVALID -j DROP

iptables -A INPUT -p tcp --dport 22 -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT
iptables -A INPUT -p tcp -m multiport --dports 80,443 -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT
iptables -A INPUT -p udp --dport 443 -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT # HTTP/3 (QUIC)

netfilter-persistent save

# ── Firewall (IPv6) ──────────────────────────────────────────────────────────

ip6tables -F INPUT
ip6tables -P INPUT DROP
ip6tables -P FORWARD DROP
ip6tables -P OUTPUT ACCEPT

ip6tables -A INPUT -i lo -j ACCEPT
ip6tables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
ip6tables -A INPUT -m conntrack --ctstate INVALID -j DROP

ip6tables -A INPUT -p tcp --dport 22 -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT
ip6tables -A INPUT -p tcp -m multiport --dports 80,443 -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT
ip6tables -A INPUT -p udp --dport 443 -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT

netfilter-persistent save

# ── fail2ban ─────────────────────────────────────────────────────────────────

apt-get install -y fail2ban

cat > /etc/fail2ban/jail.local << 'JAIL'
[DEFAULT]
bantime  = 1h
findtime = 10m
maxretry = 5

[sshd]
enabled = true
mode    = aggressive
JAIL

systemctl enable --now fail2ban

# ── Done ──────────────────────────────────────────────────────────────────────

echo ""
echo "==> VPS provisioned. Next steps:"
echo "    1. Log out and reconnect as $DEPLOY_USER"
echo "    2. Verify: docker ps, sudo iptables -L"
