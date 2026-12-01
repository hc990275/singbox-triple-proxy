#!/usr/bin/env bash
# ==============================================================================
# singbox-triple-proxy — 一键部署脚本（v1.2.0）
# sing-box 三协议代理（AnyTLS + TUIC + Hysteria2 + 端口跳跃）+ nginx 订阅分发
#
# 交互最少化：公网 IP 自动获取，密码自动生成，域名/CF 凭据可回车跳过
# 端口可自定义（留空用默认值）
#
# 安装方式：
#   bash <(curl -fsSL https://raw.githubusercontent.com/hc990275/singbox-triple-proxy/main/install.sh)
#   bash <(wget -qO- https://raw.githubusercontent.com/hc990275/singbox-triple-proxy/main/install.sh)
#
# 支持：Debian/Ubuntu (apt), RHEL/CentOS/Rocky (yum/dnf), Alpine (apk), Arch (pacman)
# ==============================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()   { echo -e "${RED}[ERR]${NC} $*" >&2; }

if [ "$(id -u)" -ne 0 ]; then err "请以 root 身份运行"; exit 1; fi

# ---------- OS / 包管理器 ----------
detect_os() {
  if [ -f /etc/os-release ]; then . /etc/os-release; OS_ID="${ID:-unknown}"; fi
  if command -v apt-get >/dev/null 2>&1; then PKG_MANAGER=apt
  elif command -v dnf >/dev/null 2>&1; then PKG_MANAGER=dnf
  elif command -v yum >/dev/null 2>&1; then PKG_MANAGER=yum
  elif command -v apk >/dev/null 2>&1; then PKG_MANAGER=apk
  elif command -v pacman >/dev/null 2>&1; then PKG_MANAGER=pacman
  else err "未检测到支持的包管理器"; exit 1; fi
  info "系统: $OS_ID, 包管理器: $PKG_MANAGER"
}
detect_os

install_deps() {
  info "安装基础依赖..."
  case "$PKG_MANAGER" in
    apt) apt-get update -qq; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl wget git python3 openssl iptables iproute2 nginx certbot python3-certbot-dns-cloudflare ;;
    dnf|yum) $PKG_MANAGER install -y curl wget git python3 openssl iptables iproute nginx certbot python3-certbot-dns-cloudflare ;;
    apk) apk update; apk add --no-cache curl wget git python3 openssl iptables iproute2 nginx certbot certbot-dns-cloudflare ;;
    pacman) pacman -Sy --noconfirm curl wget git python openssl iptables iproute2 nginx certbot certbot-dns-cloudflare ;;
  esac
  ok "基础依赖安装完成"
}
install_deps

ARCH=""
case "$(uname -m)" in x86_64|amd64) ARCH=amd64 ;; aarch64|arm64) ARCH=arm64 ;; *) err "不支持的架构"; exit 1 ;; esac
info "架构: $ARCH"

# ---------- 安装 sing-box ----------
if ! command -v sing-box >/dev/null 2>&1; then
  info "下载 sing-box 1.14.5..."
  curl -fsSL "https://github.com/SagerNet/sing-box/releases/download/v1.14.5/sing-box-1.14.5-linux-${ARCH}.tar.gz" -o /tmp/sb.tar.gz
  mkdir -p /opt/sing-box-bin
  tar -xzf /tmp/sb.tar.gz -C /opt/sing-box-bin --strip-components=1
  install -m 755 /opt/sing-box-bin/sing-box /usr/local/bin/sing-box
  rm -f /tmp/sb.tar.gz
  id sing-box >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin sing-box 2>/dev/null || true
  ok "sing-box $(sing-box version | head -1)"
else
  ok "sing-box 已安装: $(sing-box version | head -1)"
fi

# ---------- 交互式配置（最小化） ----------
echo ""
echo "=== 配置参数（留空 = 默认/自动）==="
read -rp "节点域名 (如 node.example.com，无域名直接回车): " NODE_HOST
read -rp "AnyTLS 端口 [默认 8443]: " ANYTLS_PORT
ANYTLS_PORT=${ANYTLS_PORT:-8443}
read -rp "TUIC 端口 [默认 8444]: " TUIC_PORT
TUIC_PORT=${TUIC_PORT:-8444}
read -rp "Hysteria2 端口 [默认 8445]: " HY2_PORT
HY2_PORT=${HY2_PORT:-8445}
read -rp "HY2 端口跳跃范围 [默认 20000-30000]: " HOP_RANGE
HOP_RANGE=${HOP_RANGE:-20000-30000}
HOP_START=${HOP_RANGE%-*}
HOP_END=${HOP_RANGE#*-}

# 公网 IP 自动获取
if [ -z "${NODE_IP:-}" ]; then
  info "自动获取公网 IP..."
  NODE_IP=$(curl -m 10 -sS https://api.ipify.org 2>/dev/null || curl -m 10 -sS https://ifconfig.me 2>/dev/null || echo "")
  if [ -z "$NODE_IP" ]; then
    read -rp "无法自动获取，请手动输入公网 IP: " NODE_IP
  fi
fi
info "公网 IP: $NODE_IP"

# 域名为空 -> 用 IP 作 host（自签证书）
if [ -z "$NODE_HOST" ]; then
  NODE_HOST="$NODE_IP"
  CERT_MODE="selfsigned"
  info "无域名，使用 IP $NODE_IP 作为 host，自签证书"
else
  CERT_MODE="le"
  # Cloudflare 凭据（可跳过）
  read -rp "Cloudflare API Token (DNS-01，留空跳过证书): " CF_TOKEN
  read -rp "Cloudflare Account ID (留空跳过): " CF_ACCOUNT
  if [ -z "$CF_TOKEN" ] || [ -z "$CF_ACCOUNT" ]; then
    CERT_MODE="selfsigned"
    warn "未提供 CF 凭据，将使用自签证书"
  fi
fi

# 密码自动生成
ANYTLS_PW=$(openssl rand -hex 16)
HY2_PW=$(openssl rand -hex 16)
TUIC_UUID=$(python3 -c "import uuid;print(uuid.uuid4())")
TUIC_PW=$(openssl rand -hex 16)
SUB_TOKEN=$(openssl rand -hex 16)

# ---------- 生成凭据 ----------
SECRETS_DIR="/root/.config/opencode/secrets/proxy-node"
mkdir -p "$SECRETS_DIR"; chmod 700 "$SECRETS_DIR"
cat > "$SECRETS_DIR/creds.env" <<EOF
NODE_HOST=$NODE_HOST
NODE_IP=$NODE_IP
ANYTLS_PORT=$ANYTLS_PORT
TUIC_PORT=$TUIC_PORT
HY2_PORT=$HY2_PORT
HOP_PORT_START=$HOP_START
HOP_PORT_END=$HOP_END
CERT_MODE=$CERT_MODE
ANYTLS_PASSWORD=$ANYTLS_PW
HY2_PASSWORD=$HY2_PW
TUIC_UUID=$TUIC_UUID
TUIC_PASSWORD=$TUIC_PW
SUB_TOKEN=$SUB_TOKEN
EOF
chmod 600 "$SECRETS_DIR/creds.env"
ok "凭据已生成"

# ---------- 渲染服务端配置 ----------
mkdir -p /etc/sing-box/tls
python3 - "$SECRETS_DIR/creds.env" <<'PY'
import json,sys
creds={}
for line in open(sys.argv[1]):
    if '=' in line and not line.lstrip().startswith('#'):
        k,v=line.strip().split('=',1); creds[k]=v
tls={"enabled":True,"certificate_path":"/etc/sing-box/tls/fullchain.pem",
     "key_path":"/etc/sing-box/tls/privkey.pem","server_name":creds["NODE_HOST"]}
cfg={"log":{"level":"warn","timestamp":True},"inbounds":[
  {"type":"anytls","tag":"anytls-in","listen":"0.0.0.0","listen_port":int(creds.get("ANYTLS_PORT",8443)),
   "users":[{"name":"u1","password":creds["ANYTLS_PASSWORD"]}],
   "tls":tls},
  {"type":"hysteria2","tag":"hy2-in","listen":"0.0.0.0","listen_port":int(creds.get("HY2_PORT",8445)),
   "up_mbps":300,"down_mbps":500,"users":[{"name":"u1","password":creds["HY2_PASSWORD"]}],
   "tls":tls,"masquerade":"https://cn.bing.com/"},
  {"type":"tuic","tag":"tuic-in","listen":"0.0.0.0","listen_port":int(creds.get("TUIC_PORT",8444)),
   "users":[{"name":"u1","uuid":creds["TUIC_UUID"],"password":creds["TUIC_PASSWORD"]}],
   "congestion_control":"bbr","zero_rtt_handshake":False,
   "tls":{**tls,"alpn":["h3"]}},
],"outbounds":[{"type":"direct","tag":"direct"}]}
open('/etc/sing-box/config.json','w').write(json.dumps(cfg,ensure_ascii=False,indent=2)+'\n')
PY
chmod 640 /etc/sing-box/config.json
id sing-box >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin sing-box 2>/dev/null || true
chown root:sing-box /etc/sing-box/config.json 2>/dev/null || true
ok "配置已渲染"

# ---------- 证书 ----------
if [ "$CERT_MODE" = "le" ]; then
  info "申请 Let's Encrypt 证书（DNS-01）..."
  mkdir -p /etc/letsencrypt
  printf 'dns_cloudflare_api_token = %s\n' "$CF_TOKEN" > /etc/letsencrypt/cf.ini
  chmod 600 /etc/letsencrypt/cf.ini
  certbot certonly --dns-cloudflare --dns-cloudflare-credentials /etc/letsencrypt/cf.ini \
    -d "$NODE_HOST" --non-interactive --agree-tos --email "admin@${NODE_HOST}" 2>&1 | tail -3
  if [ -d "/etc/letsencrypt/live/$NODE_HOST" ]; then
    cp /etc/letsencrypt/live/$NODE_HOST/fullchain.pem /etc/sing-box/tls/fullchain.pem
    cp /etc/letsencrypt/live/$NODE_HOST/privkey.pem /etc/sing-box/tls/privkey.pem
    chmod 640 /etc/sing-box/tls/*.pem
    chown root:sing-box /etc/sing-box/tls/*.pem 2>/dev/null || true
    cat > /etc/letsencrypt/renewal-hooks/deploy/sing-box-copy.sh <<HOOK
#!/bin/sh
cp /etc/letsencrypt/live/$NODE_HOST/fullchain.pem /etc/sing-box/tls/fullchain.pem
cp /etc/letsencrypt/live/$NODE_HOST/privkey.pem /etc/sing-box/tls/privkey.pem
chmod 640 /etc/sing-box/tls/*.pem
chown root:sing-box /etc/sing-box/tls/*.pem 2>/dev/null || true
systemctl restart sing-box
HOOK
    chmod +x /etc/letsencrypt/renewal-hooks/deploy/sing-box-copy.sh
    ok "LE 证书已申请"
  else
    warn "LE 证书申请失败，回退到自签证书"
    CERT_MODE="selfsigned"
  fi
fi

if [ "$CERT_MODE" = "selfsigned" ]; then
  info "生成自签证书（IP 模式，客户端需 skip-cert-verify）..."
  openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
    -keyout /etc/sing-box/tls/privkey.pem \
    -out /etc/sing-box/tls/fullchain.pem \
    -subj "/CN=$NODE_IP" \
    -addext "subjectAltName=IP:$NODE_IP" 2>/dev/null
  chmod 640 /etc/sing-box/tls/*.pem
  chown root:sing-box /etc/sing-box/tls/*.pem 2>/dev/null || true
  # mark creds so subscription uses skip-cert-verify
  sed -i '/^CERT_MODE=/d' "$SECRETS_DIR/creds.env"
  echo "CERT_MODE=selfsigned" >> "$SECRETS_DIR/creds.env"
  ok "自签证书已生成（IP 模式）"
fi

# ---------- 端口跳跃 ----------
info "配置端口跳跃 $HOP_START-$HOP_END -> $HY2_PORT..."
if command -v nft >/dev/null 2>&1; then
  cat > /etc/systemd/system/proxy-node-hop.service <<EOF
[Unit]
Description=HY2 UDP port-hopping redirect ($HOP_START-$HOP_END -> $HY2_PORT)
After=network-online.target sing-box.service
Wants=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'nft add table inet proxyhop 2>/dev/null || true; nft add chain inet proxyhop prerouting { type nat hook prerouting priority -100 \\; } 2>/dev/null || true; nft add rule inet proxyhop prerouting udp dport $HOP_START-$HOP_END redirect to :$HY2_PORT 2>/dev/null || true'
ExecStop=/bin/sh -c 'nft delete table inet proxyhop 2>/dev/null || true'
[Install]
WantedBy=multi-user.target
EOF
else
  cat > /etc/systemd/system/proxy-node-hop.service <<EOF
[Unit]
Description=HY2 UDP port-hopping redirect ($HOP_START-$HOP_END -> $HY2_PORT)
After=network-online.target sing-box.service
Wants=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'iptables -t nat -C PREROUTING -p udp --dport $HOP_START:$HOP_END -j REDIRECT --to-ports $HY2_PORT 2>/dev/null || iptables -t nat -A PREROUTING -p udp --dport $HOP_START:$HOP_END -j REDIRECT --to-ports $HY2_PORT'
ExecStop=/bin/sh -c 'iptables -t nat -D PREROUTING -p udp --dport $HOP_START:$HOP_END -j REDIRECT --to-ports $HY2_PORT 2>/dev/null || true'
[Install]
WantedBy=multi-user.target
EOF
fi
systemctl daemon-reload
systemctl enable --now proxy-node-hop 2>&1 | tail -1
ok "端口跳跃已配置"

# ---------- sing-box 服务 ----------
cat > /etc/systemd/system/sing-box.service <<'EOF'
[Unit]
Description=sing-box proxy service
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=sing-box
Group=sing-box
ExecStart=/usr/local/bin/sing-box run -c /etc/sing-box/config.json
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
sing-box check -C /etc/sing-box 2>&1 | tail -3
systemctl enable --now sing-box
sleep 2
if systemctl is-active --quiet sing-box; then
  ok "sing-box 服务已启动"
else
  err "sing-box 启动失败，请检查日志: journalctl -u sing-box -n 20"
  exit 1
fi

# ---------- nginx 订阅站点 ----------
mkdir -p /var/www/proxy-sub
cat > /etc/nginx/conf.d/proxy-node-sub.conf <<NGEOF
server {
    listen 80;
    server_name $NODE_HOST;

    root /var/www/proxy-sub;
    autoindex off;
    server_tokens off;

    types {
        text/yaml yaml;
        application/json json;
        text/plain txt;
    }
    default_type text/plain;

    add_header X-Robots-Tag "noindex, nofollow" always;
    add_header X-Content-Type-Options "nosniff" always;

    location ~ "^/[0-9a-f]{32}/[A-Za-z0-9._-]+$" {
        limit_except GET { deny all; }
        try_files \$uri =404;
        add_header Cache-Control "no-store" always;
        add_header X-Robots-Tag "noindex, nofollow" always;
        add_header X-Content-Type-Options "nosniff" always;
    }

    location / {
        return 404;
    }
}
NGEOF
nginx -t 2>&1 | tail -2
systemctl enable --now nginx 2>&1 | tail -1
systemctl reload nginx
ok "nginx 订阅站点已配置"

# ---------- 订阅生成脚本 ----------
mkdir -p /root/proxy-node/scripts
REPO_RAW="https://raw.githubusercontent.com/hc990275/singbox-triple-proxy/main"
for f in gen-server-config.py gen-subscription.py print-subscription-urls.sh; do
  curl -fsSL "$REPO_RAW/scripts/$f" -o "/root/proxy-node/scripts/$f" 2>/dev/null || true
done
chmod +x /root/proxy-node/scripts/*.sh 2>/dev/null || true
if [ -f /root/proxy-node/scripts/gen-subscription.py ]; then
  python3 /root/proxy-node/scripts/gen-subscription.py
fi
ok "订阅生成完成"

# ---------- 完成信息 ----------
echo ""
echo "=========================================="
echo "  部署完成！"
echo "=========================================="
echo "节点域名/Host: $NODE_HOST"
echo "公网 IP:  $NODE_IP"
echo "AnyTLS:   $NODE_IP:$ANYTLS_PORT (TCP)"
echo "TUIC:     $NODE_IP:$TUIC_PORT (UDP)"
echo "HY2:      $NODE_IP:$HY2_PORT (UDP, hop $HOP_START-$HOP_END)"
echo "证书模式: $CERT_MODE"
echo ""
echo "订阅地址:"
bash /root/proxy-node/scripts/print-subscription-urls.sh 2>/dev/null || echo "  运行 python3 /root/proxy-node/scripts/gen-subscription.py 生成"
echo ""
echo "凭据文件: $SECRETS_DIR/creds.env"
echo "=========================================="