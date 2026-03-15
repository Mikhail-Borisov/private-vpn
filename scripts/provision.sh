#!/usr/bin/env bash
# Provisions and configures an Ubuntu 24.04 VPS:
#   - System hardening (SSH, firewall, fail2ban)
#   - Docker
#   - Xray VLESS+Reality
# Idempotent — safe to re-run. Xray secrets are generated once and preserved.
# Run as root on the target VPS.
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
APT_CONF=(-o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")

# ── Configuration ────────────────────────────────────────────────────────────

DEPLOY_USER="mike"

VPS_IP="158.160.212.108"
XRAY_PORT=443
CAMOUFLAGE_DOMAIN="ads.x5.ru"
CAMOUFLAGE_PORT=443
CLIENT_NAMES=("router" "iphone-1" "iphone-2")
FINGERPRINT="chrome"
XHTTP_PATH="/api/v1/health"  # innocuous-looking path for XHTTP transport
XRAY_VERSION=""  # empty = latest stable

WARP_PROXY_PORT=40000

AWG_CONFIG="/etc/amnezia/amneziawg/awg0.conf"
AWG_INTERFACE="awg0"

SECRETS_FILE="/usr/local/etc/xray/secrets.env"
XRAY_CONFIG="/usr/local/etc/xray/config.json"

# ── Preflight ────────────────────────────────────────────────────────────────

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

# ── System update ────────────────────────────────────────────────────────────

apt-get update && apt-get upgrade -y "${APT_CONF[@]}"

# ── Unattended security upgrades ─────────────────────────────────────────────

apt-get install -y unattended-upgrades
cat > /etc/apt/apt.conf.d/20auto-upgrades << 'AUTOUPGRADE'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
AUTOUPGRADE
systemctl enable --now unattended-upgrades

# ── Deploy user ──────────────────────────────────────────────────────────────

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

# ── SSH hardening ────────────────────────────────────────────────────────────

rm -f /etc/ssh/sshd_config.d/50-cloud-init.conf

printf 'PasswordAuthentication no\nPermitRootLogin no\n' \
  > /etc/ssh/sshd_config.d/90-hardening.conf

systemctl restart ssh

# ── Journald retention ───────────────────────────────────────────────────────

mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/retention.conf << 'JOURNAL'
[Journal]
SystemMaxUse=200M
MaxRetentionSec=30d
JOURNAL
systemctl restart systemd-journald

# ── Docker ───────────────────────────────────────────────────────────────────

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

# ── AmneziaWG tunnel ─────────────────────────────────────────────────────────

if ! command -v awg &>/dev/null; then
  add-apt-repository -y ppa:amnezia/ppa
  apt-get update -qq
  apt-get install -y amneziawg amneziawg-tools
fi

if [[ ! -f "$AWG_CONFIG" ]]; then
  echo "ERROR: $AWG_CONFIG not found."
  echo "       Place your AmneziaWG client config there before running this script."
  exit 1
fi

# Ensure Table = off and PostUp route are set
if ! grep -q "^Table" "$AWG_CONFIG"; then
  sed -i '/^\[Peer\]/i Table = off\nPostUp = ip route add default dev %i metric 1000' "$AWG_CONFIG"
fi

chmod 600 "$AWG_CONFIG"

# (Re)start the tunnel
awg-quick down "$AWG_INTERFACE" 2>/dev/null || true
awg-quick up "$AWG_INTERFACE"
systemctl enable "awg-quick@${AWG_INTERFACE}"

# Verify tunnel is up
if ip link show "$AWG_INTERFACE" &>/dev/null; then
  echo "AmneziaWG tunnel $AWG_INTERFACE is up"
else
  echo "ERROR: AmneziaWG tunnel $AWG_INTERFACE failed to start"
  exit 1
fi

# ── Cloudflare WARP (fallback exit for non-whitelisted traffic) ──────────────

if ! command -v warp-cli &>/dev/null; then
  curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg \
    | gpg --yes --dearmor --output /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg
  echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ $(lsb_release -cs) main" \
    > /etc/apt/sources.list.d/cloudflare-client.list
  apt-get update -qq
  apt-get install -y cloudflare-warp
fi

if ! warp-cli registration show &>/dev/null; then
  echo "y" | script -qec "warp-cli registration new" /dev/null \
    || warp-cli registration show &>/dev/null
fi

warp-cli mode proxy
warp-cli proxy port "$WARP_PROXY_PORT"
warp-cli connect || true
for i in {1..10}; do
  if warp-cli status 2>/dev/null | grep -q "Connected"; then
    echo "Cloudflare WARP connected"
    break
  fi
  sleep 2
done

# ── Xray ─────────────────────────────────────────────────────────────────────

if ss -tlnp | grep -q ":${XRAY_PORT}\b" && ! ss -tlnp | grep ":${XRAY_PORT}\b" | grep -q xray; then
  echo "ERROR: Port $XRAY_PORT is in use by another process:"
  ss -tlnp | grep ":${XRAY_PORT}\b"
  exit 1
fi

bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" \
  @ install ${XRAY_VERSION:+--version "$XRAY_VERSION"}

# Xray service hardening: dedicated user + CAP_NET_RAW for SO_BINDTODEVICE
if ! id xray &>/dev/null; then
  useradd -r -s /usr/sbin/nologin -d /nonexistent xray
fi
XRAY_SERVICE="/etc/systemd/system/xray.service"
sed -i 's/^User=nobody$/User=xray/' "$XRAY_SERVICE"
# Ensure CAP_NET_RAW is present (needed for sockopt.interface)
if ! grep -q "CAP_NET_RAW" "$XRAY_SERVICE"; then
  sed -i 's/CAP_NET_BIND_SERVICE/CAP_NET_BIND_SERVICE CAP_NET_RAW/g' "$XRAY_SERVICE"
fi
systemctl daemon-reload

# ── Xray secrets ─────────────────────────────────────────────────────────────

mkdir -p "$(dirname "$SECRETS_FILE")"

if [[ -f "$SECRETS_FILE" ]]; then
  # shellcheck source=/dev/null
  source "$SECRETS_FILE"
  echo "Loaded existing Xray secrets from $SECRETS_FILE"
else
  KEY_OUTPUT=$(/usr/local/bin/xray x25519)
  PRIVATE_KEY=$(echo "$KEY_OUTPUT" | awk '/PrivateKey:/ {print $NF}')
  PUBLIC_KEY=$(echo "$KEY_OUTPUT" | awk '/Password:/ {print $NF}')

  {
    echo "PRIVATE_KEY=$PRIVATE_KEY"
    echo "PUBLIC_KEY=$PUBLIC_KEY"
  } > "$SECRETS_FILE"

  for i in "${!CLIENT_NAMES[@]}"; do
    uuid=$(/usr/local/bin/xray uuid)
    short_id=$(openssl rand -hex 8)
    {
      echo "UUID_${i}=$uuid"
      echo "SHORT_ID_${i}=$short_id"
    } >> "$SECRETS_FILE"
  done

  chmod 600 "$SECRETS_FILE"
  # shellcheck source=/dev/null
  source "$SECRETS_FILE"
  echo "Generated new Xray secrets in $SECRETS_FILE"
fi

# ── Xray config ──────────────────────────────────────────────────────────────

clients_json=""
for i in "${!CLIENT_NAMES[@]}"; do
  uuid_var="UUID_${i}"
  [[ -n "$clients_json" ]] && clients_json+=","
  clients_json+=$(cat <<ENTRY
    {
      "id": "${!uuid_var}",
      "email": "${CLIENT_NAMES[$i]}",
      "flow": ""
    }
ENTRY
  )
done

short_ids_json=""
for i in "${!CLIENT_NAMES[@]}"; do
  sid_var="SHORT_ID_${i}"
  [[ -n "$short_ids_json" ]] && short_ids_json+=","
  short_ids_json+="\"${!sid_var}\""
done

cat > "$XRAY_CONFIG" << EOF
{
  "dns": {
    "servers": [
      {
        "address": "https+local://1.1.1.1/dns-query",
        "skipFallback": true
      }
    ],
    "queryStrategy": "UseIP"
  },
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": $XRAY_PORT,
      "protocol": "vless",
      "settings": {
        "clients": [$clients_json],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "xhttpSettings": {
          "path": "$XHTTP_PATH",
          "mode": "stream-up"
        },
        "security": "reality",
        "realitySettings": {
          "show": false,
          "target": "$CAMOUFLAGE_DOMAIN:$CAMOUFLAGE_PORT",
          "serverNames": ["$CAMOUFLAGE_DOMAIN"],
          "privateKey": "$PRIVATE_KEY",
          "shortIds": [$short_ids_json]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"]
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "socks",
      "tag": "warp",
      "settings": {
        "servers": [
          {
            "address": "127.0.0.1",
            "port": $WARP_PROXY_PORT
          }
        ]
      }
    },
    {
      "protocol": "freedom",
      "tag": "awg",
      "streamSettings": {
        "sockopt": {
          "interface": "awg0"
        }
      }
    },
    {
      "protocol": "blackhole",
      "tag": "block"
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "domain": [
          "domain:youtube.com",
          "domain:googlevideo.com",
          "domain:ytimg.com",
          "domain:ggpht.com",
          "domain:google.com",
          "domain:google.ru",
          "domain:googleapis.com",
          "domain:gstatic.com",
          "domain:googleusercontent.com",
          "domain:instagram.com",
          "domain:cdninstagram.com",
          "domain:facebook.com",
          "domain:fbcdn.net",
          "domain:twitter.com",
          "domain:x.com",
          "domain:twimg.com",
          "domain:linkedin.com",
          "domain:whatsapp.com",
          "domain:whatsapp.net",
          "domain:telegram.org",
          "domain:t.me",
          "domain:discord.com",
          "domain:discord.gg",
          "domain:discordapp.com",
          "domain:wikipedia.org",
          "domain:wikimedia.org",
          "domain:reddit.com",
          "domain:redditmedia.com",
          "domain:redditstatic.com",
          "domain:github.com",
          "domain:githubusercontent.com",
          "domain:netflix.com",
          "domain:nflxvideo.net",
          "domain:spotify.com",
          "domain:scdn.co",
          "domain:signal.org"
        ],
        "outboundTag": "awg"
      }
    ]
  }
}
EOF

echo "Wrote Xray config to $XRAY_CONFIG"

systemctl daemon-reload
systemctl enable --now xray
systemctl restart xray

echo "Xray service status: $(systemctl is-active xray)"

# ── Firewall (IPv4) ─────────────────────────────────────────────────────────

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
iptables -A INPUT -p tcp --dport $XRAY_PORT -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT
iptables -A INPUT -p icmp --icmp-type echo-request -j ACCEPT

netfilter-persistent save

# ── Firewall (IPv6) ─────────────────────────────────────────────────────────

ip6tables -F INPUT
ip6tables -P INPUT DROP
ip6tables -P FORWARD DROP
ip6tables -P OUTPUT ACCEPT

ip6tables -A INPUT -i lo -j ACCEPT
ip6tables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
ip6tables -A INPUT -m conntrack --ctstate INVALID -j DROP

ip6tables -A INPUT -p tcp --dport 22 -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT
ip6tables -A INPUT -p tcp --dport $XRAY_PORT -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT
ip6tables -A INPUT -p icmpv6 --icmpv6-type echo-request -j ACCEPT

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

# ── Print client connection details ──────────────────────────────────────────

echo ""
echo "================================================================"
echo "  VPS provisioned. Xray client connection details:"
echo "================================================================"

for i in "${!CLIENT_NAMES[@]}"; do
  uuid_var="UUID_${i}"
  sid_var="SHORT_ID_${i}"
  name="${CLIENT_NAMES[$i]}"

  link="vless://${!uuid_var}@${VPS_IP}:${XRAY_PORT}"
  link+="?security=reality&encryption=none&type=xhttp"
  link+="&path=${XHTTP_PATH}&fp=${FINGERPRINT}"
  link+="&sni=${CAMOUFLAGE_DOMAIN}&pbk=${PUBLIC_KEY}"
  link+="&sid=${!sid_var}#${name}"

  echo ""
  echo "── $name ──"
  echo "$link"
done

echo ""
echo "================================================================"
echo "  XKeen outbound config (for Keenetic router)"
echo "================================================================"
echo ""

cat << EOF
{
  "outbounds": [
    {
      "protocol": "vless",
      "tag": "vless-reality",
      "settings": {
        "vnext": [
          {
            "address": "$VPS_IP",
            "port": $XRAY_PORT,
            "users": [
              {
                "id": "$UUID_0",
                "encryption": "none",
                "flow": ""
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "xhttp",
        "xhttpSettings": {
          "path": "$XHTTP_PATH"
        },
        "security": "reality",
        "realitySettings": {
          "fingerprint": "$FINGERPRINT",
          "serverName": "$CAMOUFLAGE_DOMAIN",
          "publicKey": "$PUBLIC_KEY",
          "shortId": "$SHORT_ID_0"
        }
      }
    }
  ]
}
EOF

echo ""
echo "Next steps:"
echo "  1. Log out and reconnect as $DEPLOY_USER"
echo "  2. Verify: docker ps, sudo iptables -L"
echo "  3. Scan QR codes on iPhones (install qrencode for terminal QR):"
echo "     apt-get install -y qrencode"
echo "     echo 'vless://...' | qrencode -t ANSIUTF8"
