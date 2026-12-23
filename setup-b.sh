#!/usr/bin/env bash
set -Eeuo pipefail
report_error(){ local rc=$?; echo "ERROR: setup-b.sh failed at line ${BASH_LINENO[0]}: ${BASH_COMMAND}" >&2; exit "$rc"; }
trap report_error ERR
A_IP=""; A_PUBLIC_KEY=""
usage(){ echo "Usage: $0 --a-ip <A_PUBLIC_IP> --a-public-key <WG_A_PUBLIC_KEY>" >&2; exit 2; }
while [[ $# -gt 0 ]]; do case "$1" in --a-ip) A_IP=${2:-}; shift 2;; --a-public-key) A_PUBLIC_KEY=${2:-}; shift 2;; -h|--help) usage;; *) usage;; esac; done
[[ -n "$A_IP" && -n "$A_PUBLIC_KEY" ]] || usage
[[ $EUID -eq 0 ]] || { echo "Run as root" >&2; exit 1; }
. /etc/os-release; [[ "${ID:-}" =~ ^(debian|ubuntu)$ ]] || { echo "Debian/Ubuntu required" >&2; exit 1; }
BACKUP=/var/backups/moonray; mkdir -p "$BACKUP"; chmod 700 "$BACKUP"
backup(){
  local f=$1
  if [[ -e "$f" ]]; then
    cp -a "$f" "$BACKUP/$(basename "$f").$(date +%Y%m%d%H%M%S).bak"
  fi
}
export DEBIAN_FRONTEND=noninteractive
dpkg --configure -a
apt-get -o Acquire::Retries=3 update
apt-get -o Dpkg::Options::=--force-confold install -y --no-install-recommends wireguard-tools dnsmasq nftables iproute2 iptables curl
WG_PRIV=/etc/wireguard/wg-eu-private.key; WG_PUB=/etc/wireguard/wg-eu-public.key
install -d -m 700 /etc/wireguard
if [[ ! -s "$WG_PRIV" ]]; then umask 077; wg genkey > "$WG_PRIV"; fi
chmod 600 "$WG_PRIV"; wg pubkey < "$WG_PRIV" > "$WG_PUB"; chmod 644 "$WG_PUB"
WG=/etc/wireguard/wg-eu.conf; backup "$WG"
cat > "$WG" <<EOF_WG
[Interface]
Address = 10.200.0.2/30
ListenPort = 35180
PrivateKey = $(cat "$WG_PRIV")
Table = off
MTU = 1280

[Peer]
PublicKey = $A_PUBLIC_KEY
AllowedIPs = 10.200.0.1/32
Endpoint = $A_IP:51820
PersistentKeepalive = 25
EOF_WG
chmod 600 "$WG"
# Forwarding and NAT are kept in a dedicated fragment so existing firewall rules remain intact.
sysctl -w net.ipv4.ip_forward=1 >/dev/null
install -d -m 755 /etc/sysctl.d
printf 'net.ipv4.ip_forward=1\n' > /etc/sysctl.d/99-moonray-forward.conf
NFT_DIR=/etc/nftables.d; install -d -m 755 "$NFT_DIR"
NFT_FRAGMENT=$NFT_DIR/moonray.nft; backup "$NFT_FRAGMENT"
cat > "$NFT_FRAGMENT" <<'EOF_NFT'
table ip moonray {
  chain forward { type filter hook forward priority 0; policy accept; tcp flags syn tcp option maxseg size set rt mtu; }
  chain postrouting { type nat hook postrouting priority 100; policy accept; ip saddr 10.200.0.0/30 masquerade; }
 }
EOF_NFT
NFT=/etc/nftables.conf
if [[ -f "$NFT" ]]; then
  backup "$NFT"
  if ! grep -Fq '/etc/nftables.d/' "$NFT"; then
    printf '\ninclude "%s"\n' "$NFT_FRAGMENT" >> "$NFT"
  fi
else
  printf 'include "%s"\n' "$NFT_FRAGMENT" > "$NFT"
fi
if nft list table ip moonray >/dev/null 2>&1; then nft delete table ip moonray; fi
nft -f "$NFT_FRAGMENT"
DNS=/etc/dnsmasq.d/moonray.conf; backup "$DNS"
cat > "$DNS" <<'EOF_DNS'
interface=wg-eu
listen-address=10.200.0.2
bind-interfaces
no-resolv
server=1.1.1.1
cache-size=1000
EOF_DNS
install -d -m 755 /etc/systemd/system/dnsmasq.service.d
cat > /etc/systemd/system/dnsmasq.service.d/moonray-wg.conf <<'EOF_DNS_UNIT'
[Unit]
Requires=wg-quick@wg-eu.service
After=wg-quick@wg-eu.service
EOF_DNS_UNIT
systemctl daemon-reload; systemctl enable wg-quick@wg-eu dnsmasq nftables >/dev/null
systemctl restart nftables
systemctl restart wg-quick@wg-eu || systemctl start wg-quick@wg-eu
systemctl restart dnsmasq
printf '\nServer B public key: %s\n' "$(cat "$WG_PUB")"
printf 'Pass it to setup-a.sh with --b-public-key\n'
