#!/usr/bin/env bash
# Provisions and configures an Ubuntu 24.04 VPS:
#   - System hardening (SSH, firewall, fail2ban)
#   - Docker
#   - Xray VLESS+TCP+Vision+Reality
# Idempotent — safe to re-run. Xray secrets are generated once and preserved.
# Run as root on the target VPS.
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
APT_CONF=(-o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")

# ── Configuration ────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../config/env.sh
source "${SCRIPT_DIR}/../config/env.sh"

# Derived paths (not user-configurable)
SECRETS_FILE="/usr/local/etc/xray/secrets.env"
XRAY_CONFIG="/usr/local/etc/xray/config.json"
WHITELIST_FILE="${SCRIPT_DIR}/../config/whitelist.txt"
AWG_CONF_DIR="/etc/amnezia/amneziawg"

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

if ! id "$VPS_USER" &>/dev/null; then
  useradd -m -s /bin/bash "$VPS_USER"
fi
usermod -aG sudo "$VPS_USER"
echo "$VPS_USER ALL=(ALL:ALL) NOPASSWD: ALL" > "/etc/sudoers.d/$VPS_USER"
chmod 0440 "/etc/sudoers.d/$VPS_USER"

mkdir -p "/home/$VPS_USER/.ssh"
cp /root/.ssh/authorized_keys "/home/$VPS_USER/.ssh/authorized_keys"
chown -R "$VPS_USER:$VPS_USER" "/home/$VPS_USER/.ssh"
chmod 700 "/home/$VPS_USER/.ssh"
chmod 600 "/home/$VPS_USER/.ssh/authorized_keys"

# ── SSH hardening ────────────────────────────────────────────────────────────

rm -f /etc/ssh/sshd_config.d/50-cloud-init.conf

printf 'Port %s\nPasswordAuthentication no\nPermitRootLogin no\n' "$SSH_PORT" \
  > /etc/ssh/sshd_config.d/90-hardening.conf

# sshd restart is deferred until after firewall rules allow the new port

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

usermod -aG docker "$VPS_USER"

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

# ── AmneziaWG tunnels ────────────────────────────────────────────────────────

if ! command -v awg &>/dev/null; then
  add-apt-repository -y ppa:amnezia/ppa
  apt-get update -qq
  apt-get install -y amneziawg amneziawg-tools
fi

mkdir -p "$AWG_CONF_DIR"

# Stop old single-tunnel setup if present
if systemctl is-enabled "awg-quick@awg0" &>/dev/null; then
  awg-quick down awg0 2>/dev/null || true
  systemctl disable "awg-quick@awg0" 2>/dev/null || true
  rm -f "$AWG_CONF_DIR/awg0.conf"
  echo "Removed legacy awg0 tunnel"
fi

# Stop AWG tunnels that are no longer in AWG_TUNNELS
for conf in "$AWG_CONF_DIR"/awg-*.conf; do
  [[ -f "$conf" ]] || continue
  iface=$(basename "$conf" .conf)
  tunnel="${iface#awg-}"
  found=0
  for t in "${AWG_TUNNELS[@]}"; do [[ "$t" == "$tunnel" ]] && found=1 && break; done
  if [[ $found -eq 0 ]]; then
    awg-quick down "$iface" 2>/dev/null || true
    systemctl disable "awg-quick@${iface}" 2>/dev/null || true
    rm -f "$conf"
    echo "Removed stale tunnel $iface"
  fi
done

awg_metric=1000
for tunnel in "${AWG_TUNNELS[@]}"; do
  iface="awg-${tunnel}"
  local_conf="${SCRIPT_DIR}/../config/awg-${tunnel}.conf"
  vps_conf="${AWG_CONF_DIR}/${iface}.conf"

  # Deploy config
  if [[ -f "$local_conf" ]]; then
    cp "$local_conf" "$vps_conf"
    echo "Deployed AWG config for $iface"
  elif [[ ! -f "$vps_conf" ]]; then
    echo "ERROR: config/awg-${tunnel}.conf not found."
    exit 1
  fi

  # Ensure Table = off and PostUp route are set (unique metric per tunnel)
  if ! grep -q "^Table" "$vps_conf"; then
    sed -i "/^\[Peer\]/i Table = off\nPostUp = ip route add default dev %i metric $awg_metric" "$vps_conf"
  fi
  awg_metric=$((awg_metric + 1))

  # Generate and inject I1-I5 QUIC decoy packets
  if ! grep -q "^I1" "$vps_conf"; then
    ipackets=$(python3 -c "
import os, struct
def vi2(v): return struct.pack('>H', 0x4000 | v)
dcid = os.urandom(8)
sizes = (231, 180, 130, 110, 90)
pkts = []
for i, (hdr, extra, pn, sz) in enumerate([
    (bytes([0xC0,0,0,0,1]), bytes([8])+dcid+bytes([0,0]), 1, sizes[0]),
    (bytes([0xC0,0,0,0,1]), bytes([8])+dcid+bytes([0,0]), 2, sizes[1]),
    (bytes([0xE0,0,0,0,1]), bytes([8])+dcid+bytes([0]),   0, sizes[2]),
]):
    p = os.urandom(sz)
    pkt = hdr + extra + vi2(1+len(p)) + bytes([pn]) + p
    pkts.append(pkt.hex())
pkts.append((bytes([0x40])+dcid+bytes([3])+os.urandom(sizes[3])).hex())
pkts.append((bytes([0x40])+dcid+bytes([4])+os.urandom(sizes[4])).hex())
for i, p in enumerate(pkts, 1): print(f'I{i} = <b 0x{p}>')
")
    while IFS= read -r line; do
      sed -i "/^H4/a\\$line" "$vps_conf"
    done <<< "$(echo "$ipackets" | tac)"
    echo "Injected I1-I5 QUIC decoy packets into $iface config"
  fi

  chmod 600 "$vps_conf"

  # (Re)start the tunnel detached from SSH to survive route changes
  awg-quick down "$iface" 2>/dev/null || true
  nohup awg-quick up "$iface" &>/dev/null &
  pid=$!
  systemctl enable "awg-quick@${iface}"

  # Wait for interface to appear (up to 10s)
  for _attempt in $(seq 1 20); do
    if ip link show "$iface" &>/dev/null; then
      break
    fi
    sleep 0.5
  done
  wait "$pid" 2>/dev/null || true

  if ip link show "$iface" &>/dev/null; then
    echo "AmneziaWG tunnel $iface is up"
  else
    echo "ERROR: AmneziaWG tunnel $iface failed to start"
    exit 1
  fi
done

# ── AWG health check (systemd timer) ────────────────────────────────────────

# Build interface list for health check script
awg_ifaces=""
for tunnel in "${AWG_TUNNELS[@]}"; do
  awg_ifaces+="awg-${tunnel} "
done

cat > /usr/local/bin/awg-health-check << HEALTH
#!/usr/bin/env bash
# Ping a reliable IP through each AWG interface; restart if unreachable.
PING_TARGET="1.1.1.1"

for iface in $awg_ifaces; do
  if ! ip link show "\$iface" &>/dev/null \\
     || ! ping -c2 -W5 -I "\$iface" "\$PING_TARGET" &>/dev/null; then
    echo "AWG health check failed — restarting \$iface"
    awg-quick down "\$iface" 2>/dev/null || true
    awg-quick up "\$iface"
  fi
done
HEALTH
chmod +x /usr/local/bin/awg-health-check

cat > /etc/systemd/system/awg-health-check.service << 'SVC'
[Unit]
Description=AmneziaWG tunnel health check

[Service]
Type=oneshot
ExecStart=/usr/local/bin/awg-health-check
SVC

cat > /etc/systemd/system/awg-health-check.timer << 'TIMER'
[Unit]
Description=Run AWG health check every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
TIMER

systemctl daemon-reload
systemctl enable --now awg-health-check.timer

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
warp-cli proxy port "$WARP_SOCKS_PORT"
warp-cli connect || true
for i in {1..10}; do
  if warp-cli status 2>/dev/null | grep -q "Connected"; then
    echo "Cloudflare WARP connected"
    break
  fi
  sleep 2
done

# ── Log rotation ────────────────────────────────────────────────────────────

cat > /etc/logrotate.d/cloudflare-warp << 'LOGROTATE'
/var/log/cloudflare-warp/*.log {
  weekly
  rotate 2
  compress
  missingok
  notifempty
}
LOGROTATE

# Tighten default syslog rotation (4 weeks → 2 weeks)
sed -i 's/rotate 4/rotate 2/' /etc/logrotate.d/rsyslog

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

if [[ ! -f "$SECRETS_FILE" ]]; then
  KEY_OUTPUT=$(/usr/local/bin/xray x25519)
  PRIVATE_KEY=$(echo "$KEY_OUTPUT" | awk '/PrivateKey:/ {print $NF}')
  PUBLIC_KEY=$(echo "$KEY_OUTPUT" | awk '/Password:/ {print $NF}')

  {
    echo "PRIVATE_KEY=$PRIVATE_KEY"
    echo "PUBLIC_KEY=$PUBLIC_KEY"
  } > "$SECRETS_FILE"
  chmod 600 "$SECRETS_FILE"
  echo "Generated x25519 keypair in $SECRETS_FILE"
fi

# shellcheck source=/dev/null
source "$SECRETS_FILE"

# Generate UUID + Short ID for any new clients
for i in "${!XRAY_CLIENTS[@]}"; do
  uuid_var="UUID_${i}"
  if [[ -z "${!uuid_var:-}" ]]; then
    uuid=$(/usr/local/bin/xray uuid)
    short_id=$(openssl rand -hex 8)
    {
      echo "UUID_${i}=$uuid"
      echo "SHORT_ID_${i}=$short_id"
    } >> "$SECRETS_FILE"
    echo "Generated secrets for client ${XRAY_CLIENTS[$i]} (index $i)"
  fi
done

# Reload after appending new entries
# shellcheck source=/dev/null
source "$SECRETS_FILE"

# ── Xray config ──────────────────────────────────────────────────────────────

clients_json=""
for i in "${!XRAY_CLIENTS[@]}"; do
  uuid_var="UUID_${i}"
  [[ -n "$clients_json" ]] && clients_json+=","
  clients_json+=$(cat <<ENTRY
    {
      "id": "${!uuid_var}",
      "email": "${XRAY_CLIENTS[$i]}",
      "flow": "xtls-rprx-vision"
    }
ENTRY
  )
done

short_ids_json=""
for i in "${!XRAY_CLIENTS[@]}"; do
  sid_var="SHORT_ID_${i}"
  [[ -n "$short_ids_json" ]] && short_ids_json+=","
  short_ids_json+="\"${!sid_var}\""
done

# Build whitelist arrays from config file (domains and IP-CIDRs)
if [[ ! -f "$WHITELIST_FILE" ]]; then
  echo "ERROR: $WHITELIST_FILE not found."
  exit 1
fi
whitelist_domains=""
whitelist_ips=""
while IFS= read -r line; do
  line="${line%%#*}"   # strip comments
  line="${line// /}"   # strip spaces
  [[ -z "$line" ]] && continue
  if [[ "$line" == */* ]]; then
    [[ -n "$whitelist_ips" ]] && whitelist_ips+=","$'\n'
    whitelist_ips+="          \"${line}\""
  else
    [[ -n "$whitelist_domains" ]] && whitelist_domains+=","$'\n'
    whitelist_domains+="          \"domain:${line}\""
  fi
done < "$WHITELIST_FILE"

# Build AWG outbounds JSON
awg_outbounds=""
awg_selector=""
for tunnel in "${AWG_TUNNELS[@]}"; do
  iface="awg-${tunnel}"
  [[ -n "$awg_outbounds" ]] && awg_outbounds+=","
  awg_outbounds+=$(cat <<OUTBOUND
    {
      "protocol": "freedom",
      "tag": "$iface",
      "streamSettings": {
        "sockopt": {
          "interface": "$iface"
        }
      }
    }
OUTBOUND
  )
  [[ -n "$awg_selector" ]] && awg_selector+=","
  awg_selector+="\"$iface\""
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
  "observatory": {
    "subjectSelector": [$awg_selector],
    "probeInterval": "30s",
    "probeURL": "https://www.google.com/generate_204"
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
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "target": "$REALITY_TARGET_DOMAIN:$REALITY_TARGET_PORT",
          "serverNames": ["$REALITY_TARGET_DOMAIN"],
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
            "port": $WARP_SOCKS_PORT
          }
        ]
      }
    },
$awg_outbounds,
    {
      "protocol": "blackhole",
      "tag": "block"
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "balancers": [
      {
        "tag": "awg-pool",
        "selector": [$awg_selector],
        "strategy": {
          "type": "$AWG_BALANCER"
        }
      }
    ],
    "rules": [
      {
        "type": "field",
        "domain": [
$whitelist_domains
        ],
        "balancerTag": "awg-pool"
      },
      {
        "type": "field",
        "ip": [
$whitelist_ips
        ],
        "balancerTag": "awg-pool"
      }
    ]
  }
}
EOF

echo "Wrote Xray config to $XRAY_CONFIG"

# Validate config before restarting
if ! /usr/local/bin/xray run -test -c "$XRAY_CONFIG"; then
  echo "ERROR: Xray config validation failed"
  exit 1
fi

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

iptables -A INPUT -p tcp --dport $SSH_PORT -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT
iptables -A INPUT -p tcp --dport $XRAY_PORT -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT
# ICMP disabled — matches sberbank.ru reference profile (no ping reply)

netfilter-persistent save

# Restart sshd now that the firewall allows the new port
systemctl restart ssh

# ── Firewall (IPv6) ─────────────────────────────────────────────────────────

ip6tables -F INPUT
ip6tables -P INPUT DROP
ip6tables -P FORWARD DROP
ip6tables -P OUTPUT ACCEPT

ip6tables -A INPUT -i lo -j ACCEPT
ip6tables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
ip6tables -A INPUT -m conntrack --ctstate INVALID -j DROP

ip6tables -A INPUT -p tcp --dport $SSH_PORT -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT
ip6tables -A INPUT -p tcp --dport $XRAY_PORT -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT
# ICMPv6 disabled — matches sberbank.ru reference profile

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

for i in "${!XRAY_CLIENTS[@]}"; do
  uuid_var="UUID_${i}"
  sid_var="SHORT_ID_${i}"
  name="${XRAY_CLIENTS[$i]}"

  link="vless://${!uuid_var}@${VPS_PUBLIC_IP}:${XRAY_PORT}"
  link+="?security=reality&encryption=none&type=tcp"
  link+="&flow=xtls-rprx-vision&fp=${REALITY_TLS_FINGERPRINT}"
  link+="&sni=${REALITY_TARGET_DOMAIN}&pbk=${PUBLIC_KEY}"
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
            "address": "$VPS_PUBLIC_IP",
            "port": $XRAY_PORT,
            "users": [
              {
                "id": "$UUID_0",
                "encryption": "none",
                "flow": "xtls-rprx-vision"
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "fingerprint": "$REALITY_TLS_FINGERPRINT",
          "serverName": "$REALITY_TARGET_DOMAIN",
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
echo "  1. Log out and reconnect as $VPS_USER"
echo "  2. Verify: docker ps, sudo iptables -L"
echo "  3. Scan QR codes on iPhones (install qrencode for terminal QR):"
echo "     apt-get install -y qrencode"
echo "     echo 'vless://...' | qrencode -t ANSIUTF8"
