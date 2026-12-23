#!/usr/bin/env bash
set -Eeuo pipefail
report_error(){ local rc=$?; echo "ERROR: setup-a.sh failed at line ${BASH_LINENO[0]}: ${BASH_COMMAND}" >&2; exit "$rc"; }
trap report_error ERR

DOMAIN=""; B_PUBLIC_KEY=""
usage(){ echo "Usage: $0 --domain <HY2_DOMAIN> [--b-public-key <WG_B_PUBLIC_KEY>]" >&2; exit 2; }
while [[ $# -gt 0 ]]; do case "$1" in
  --domain) DOMAIN=${2:-}; shift 2;;
  --b-public-key) B_PUBLIC_KEY=${2:-}; shift 2;;
  -h|--help) usage;; *) echo "Unknown option: $1" >&2; usage;; esac; done
[[ -n "$DOMAIN" ]] || usage
[[ $EUID -eq 0 ]] || { echo "Run as root" >&2; exit 1; }
. /etc/os-release
[[ "${ID:-}" =~ ^(debian|ubuntu)$ ]] || { echo "Debian/Ubuntu required" >&2; exit 1; }

BACKUP=/var/backups/moonray; mkdir -p "$BACKUP"; chmod 700 "$BACKUP"
backup(){
  local f=$1
  if [[ -e "$f" ]]; then
    cp -a "$f" "$BACKUP/$(basename "$f").$(date +%Y%m%d%H%M%S).bak"
  fi
}
install -d -m 700 /etc/wireguard /etc/xray
install -d -m 750 /var/lib/xray/cert
export DEBIAN_FRONTEND=noninteractive
dpkg --configure -a
apt-get -o Acquire::Retries=3 update
apt-get -o Dpkg::Options::=--force-confold install -y --no-install-recommends wireguard-tools curl ca-certificates certbot nginx iproute2 iptables nftables openssl jq unzip

# Install or update Xray-core only when absent.
if ! command -v xray >/dev/null 2>&1; then
  arch=$(dpkg --print-architecture); case "$arch" in amd64) xa=Xray-linux-64.zip;; arm64) xa=Xray-linux-arm64-v8a.zip;; *) echo "Unsupported architecture: $arch" >&2; exit 1;; esac
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  url=$(curl -fsSL https://api.github.com/repos/XTLS/Xray-core/releases/latest | jq -r '.assets[] | select(.name=="'"$xa"'") | .browser_download_url' | head -n1)
  [[ -n "$url" && "$url" != null ]] || { echo "Cannot find Xray release" >&2; exit 1; }
  curl -fL "$url" -o "$tmp/xray.zip"; unzip -q "$tmp/xray.zip" xray -d "$tmp"; install -m 0755 "$tmp/xray" /usr/local/bin/xray
fi
id xray >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin xray

WG_PRIV=/etc/wireguard/wg-eu-private.key; WG_PUB=/etc/wireguard/wg-eu-public.key
if [[ ! -s "$WG_PRIV" ]]; then umask 077; wg genkey > "$WG_PRIV"; fi
chmod 600 "$WG_PRIV"; wg pubkey < "$WG_PRIV" > "$WG_PUB"; chmod 644 "$WG_PUB"

# Obtain a certificate once. Renewals are handled by certbot's timer.
if [[ ! -s /var/lib/xray/cert/fullchain.pem || ! -s /var/lib/xray/cert/privkey.pem ]]; then
  systemctl stop nginx 2>/dev/null || true
  certbot certonly --standalone --non-interactive --agree-tos --register-unsafely-without-email -d "$DOMAIN"
  install -m 644 "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" /var/lib/xray/cert/fullchain.pem
  install -m 640 "/etc/letsencrypt/live/$DOMAIN/privkey.pem" /var/lib/xray/cert/privkey.pem
fi
# Xray and Nginx both need to read the certificate. Keep the private key
# inaccessible to other users while granting access through the xray group.
usermod -a -G xray www-data
chown xray:xray /var/lib/xray/cert /var/lib/xray/cert/fullchain.pem /var/lib/xray/cert/privkey.pem
chmod 750 /var/lib/xray/cert
chmod 640 /var/lib/xray/cert/fullchain.pem /var/lib/xray/cert/privkey.pem

WG=/etc/wireguard/wg-eu.conf; backup "$WG"
EXISTING_PEERS=""
if [[ -z "$B_PUBLIC_KEY" && -f "$WG" ]]; then
  EXISTING_PEERS=$(awk 'BEGIN { found=0 } /^\[Peer\]$/ { found=1 } found { print }' "$WG")
fi
cat > "$WG" <<EOF_WG
[Interface]
Address = 10.200.0.1/30
ListenPort = 51820
PrivateKey = $(cat "$WG_PRIV")
Table = off
MTU = 1280
PostUp = ip route replace default dev %i table 200; ip rule add pref 100 from 10.200.0.1/32 table 200 2>/dev/null || true
PostDown = ip rule del pref 100 from 10.200.0.1/32 table 200 2>/dev/null || true; ip route del default dev %i table 200 2>/dev/null || true
EOF_WG
if [[ -n "$B_PUBLIC_KEY" ]]; then cat >> "$WG" <<EOF_WG

[Peer]
PublicKey = $B_PUBLIC_KEY
AllowedIPs = 0.0.0.0/0
EOF_WG
elif [[ -n "$EXISTING_PEERS" ]]; then
  printf '\n%s\n' "$EXISTING_PEERS" >> "$WG"
fi
chmod 600 "$WG"

XRAY_CFG=/usr/local/etc/xray/config.json; install -d -m 755 /usr/local/etc/xray; backup "$XRAY_CFG"
SHORT_FILE=/etc/xray/hy2-short-id
if [[ ! -s "$SHORT_FILE" ]]; then umask 077; openssl rand -hex 16 > "$SHORT_FILE"; fi
SHORT_ID=$(cat "$SHORT_FILE")
cat > "$XRAY_CFG" <<EOF_X
{
  "log": {"loglevel": "warning"},
  "dns": {"servers": ["10.200.0.2"], "queryStrategy": "UseIPv4"},
  "inbounds": [{
    "tag": "Hysteria2", "listen": "0.0.0.0", "port": 443, "protocol": "hysteria",
    "settings": {"version": 2, "clients": [{"auth": "$SHORT_ID"}]},
    "streamSettings": {"network": "hysteria", "security": "tls",
      "tlsSettings": {"serverName": "$DOMAIN", "alpn": ["h3"], "certificates": [{"certificateFile": "/var/lib/xray/cert/fullchain.pem", "keyFile": "/var/lib/xray/cert/privkey.pem"}]},
      "hysteriaSettings": {"version": 2}
    }
  }],
  "outbounds": [{"tag": "direct", "protocol": "freedom", "sendThrough": "10.200.0.1", "settings": {"domainStrategy": "UseIPv4"}}]
}
EOF_X
chmod 640 "$XRAY_CFG"; chown root:xray "$XRAY_CFG"

cat > /etc/systemd/system/xray.service <<'EOF_SVC'
[Unit]
Description=Xray Service
After=network-online.target wg-quick@wg-eu.service
Wants=network-online.target
[Service]
User=xray
Group=xray
ExecStart=/usr/local/bin/xray run -config /usr/local/etc/xray/config.json
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
Restart=on-failure
RestartSec=3
[Install]
WantedBy=multi-user.target
EOF_SVC

# Static Happ subscription with the requested response headers.
ROUTING=$(jq -nc --arg n MoonRay '{Name:$n,GlobalProxy:"true",RouteOrder:"block-proxy-direct",RemoteDNSType:"DoH",RemoteDNSDomain:"https://dns.google/dns-query",RemoteDNSIP:"8.8.4.4",DomesticDNSType:"DoH",DomesticDNSDomain:"https://common.dot.dns.yandex.net/dns-query",DomesticDNSIP:"77.88.8.8",Geoipurl:"https://cdn.jsdelivr.net/gh/Loyalsoldier/v2ray-rules-dat@release/geoip.dat",Geositeurl:"https://cdn.jsdelivr.net/gh/Loyalsoldier/v2ray-rules-dat@release/geosite.dat",DnsHosts:{},DirectSites:["geosite:category-ru","geosite:private"],DirectIp:["geoip:private","geoip:ru"],ProxySites:[],ProxyIp:[],BlockSites:["geosite:category-ads"],BlockIp:[],DomainStrategy:"IPIfNonMatch",FakeDNS:"false",UseChunkFiles:"false"}')
ROUTING_B64=$(printf %s "$ROUTING" | base64 -w0)
SUBDIR=/var/www/moonray; install -d -m 755 "$SUBDIR"
cat > "$SUBDIR/subscription.json" <<EOF_SUB
[{"log":{"loglevel":"warning"},"outbounds":[{"tag":"proxy","protocol":"hysteria","settings":{"version":2,"address":"$DOMAIN","port":443},"streamSettings":{"network":"hysteria","security":"tls","tlsSettings":{"serverName":"$DOMAIN","alpn":["h3"]},"hysteriaSettings":{"version":2,"auth":"$SHORT_ID"}}}],"remarks":"MoonRay"}]
EOF_SUB
chmod 644 "$SUBDIR/subscription.json"
cat > /etc/nginx/sites-available/moonray <<EOF_NG
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name $DOMAIN;
    ssl_certificate /var/lib/xray/cert/fullchain.pem;
    ssl_certificate_key /var/lib/xray/cert/privkey.pem;
    location = /moonray-subscription.json {
        root /var/www/moonray;
        default_type application/json;
        add_header profile-title "base64:TW9vblJheQ==" always;
        add_header routing "happ://routing/onadd/$ROUTING_B64" always;
        add_header routing-enable "0" always;
        try_files /subscription.json =404;
    }
    location / { return 404; }
}
EOF_NG
ln -sfn /etc/nginx/sites-available/moonray /etc/nginx/sites-enabled/moonray
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl daemon-reload
systemctl enable wg-quick@wg-eu xray nginx certbot.timer >/dev/null
systemctl restart wg-quick@wg-eu || systemctl start wg-quick@wg-eu
systemctl restart xray nginx
systemctl is-active --quiet wg-quick@wg-eu
systemctl is-active --quiet xray
systemctl is-active --quiet nginx
cat >/etc/letsencrypt/renewal-hooks/deploy/moonray-xray.sh <<'EOF_HOOK'
#!/usr/bin/env bash
set -e
DOMAIN=$(basename "$RENEWED_LINEAGE")
install -m 644 "$RENEWED_LINEAGE/fullchain.pem" /var/lib/xray/cert/fullchain.pem
install -m 640 "$RENEWED_LINEAGE/privkey.pem" /var/lib/xray/cert/privkey.pem
chown xray:xray /var/lib/xray/cert /var/lib/xray/cert/fullchain.pem /var/lib/xray/cert/privkey.pem
chmod 750 /var/lib/xray/cert
chmod 640 /var/lib/xray/cert/fullchain.pem /var/lib/xray/cert/privkey.pem
systemctl restart xray nginx
EOF_HOOK
chmod 755 /etc/letsencrypt/renewal-hooks/deploy/moonray-xray.sh

printf '\nServer A public key: %s\n' "$(cat "$WG_PUB")"
printf 'Run setup-b.sh with this key, then rerun: %s --domain %q --b-public-key <B_PUBLIC_KEY>\n' "$0" "$DOMAIN"
if [[ -n "$B_PUBLIC_KEY" ]]; then
  printf 'Happ subscription: https://%s/moonray-subscription.json\n' "$DOMAIN"
  printf 'Hysteria2 link: hy2://%s@%s:443/?sni=%s&alpn=h3#MoonRay%%20Hy2\n' "$SHORT_ID" "$DOMAIN" "$DOMAIN"
fi
