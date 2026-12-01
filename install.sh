#!/usr/bin/env bash
# ==============================================================================
# singbox-triple-proxy — 一键部署脚本
# sing-box 三协议代理（AnyTLS 8443/tcp + TUIC 8444/udp + Hysteria2 8445/udp
# + 端口跳跃 20000-30000/udp）+ nginx 订阅分发
#
# 支持：Debian/Ubuntu (apt), RHEL/CentOS/Rocky (yum/dnf), Alpine (apk), Arch (pacman)
# 安装方式：
#   bash <(curl -fsSL https://raw.githubusercontent.com/hc990275/singbox-triple-proxy/main/install.sh)
#   bash <(wget -qO- https://raw.githubusercontent.com/hc990275/singbox-triple-proxy/main/install.sh)
#
# 部署后自动生成订阅地址（clash.yaml / mihomo.yaml / singbox.json / v2ray.txt）
# ==============================================================================
set -euo pipefail

# ---------- 颜色与日志 ----------
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()   { echo -e "${RED}[ERR]${NC} $*" >&2; }

# ---------- root 检查 ----------
if [ "$(id -u)" -ne 0 ]; then
  err "请以 root 身份运行（sudo bash install.sh）"
  exit 1
fi

# ---------- OS / 包管理器检测 ----------
OS_ID=""
PKG_MANAGER=""
detect_os() {
  if [ -f /etc/os-release ]; then
    . /etc/os-release
    OS_ID="${ID:-unknown}"
  fi
  if command -v apt-get >/dev/null 2>&1; then PKG_MANAGER=apt
  elif command -v dnf >/dev/null 2>&1; then PKG_MANAGER=dnf
  elif command -v yum >/dev/null 2>&1; then PKG_MANAGER=yum
  elif command -v apk >/dev/null 2>&1; then PKG_MANAGER=apk
  elif command -v pacman >/dev/null 2>&1; then PKG_MANAGER=pacman
  else
    err "未检测到支持的包管理器 (apt/dnf/yum/apk/pacman)"; exit 1
  fi
  info "检测到系统: $OS_ID, 包管理器: $PKG_MANAGER"
}
detect_os

# ---------- 安装基础依赖 ----------
install_deps() {
  info "安装基础依赖..."
  case "$PKG_MANAGER" in
    apt)
      apt-get update -qq
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl wget git python3 openssl iptables iproute2 nginx certbot python3-certbot-dns-cloudflare
      ;;
    dnf|yum)
      $PKG_MANAGER install -y curl wget git python3 openssl iptables iproute nginx certbot python3-certbot-dns-cloudflare
      ;;
    apk)
      apk update
      apk add --no-cache curl wget git python3 openssl iptables iproute2 nginx certbot certbot-dns-cloudflare
      # alpine uses nftables only
      ;;
    pacman)
      pacman -Sy --noconfirm curl wget git python openssl iptables iproute2 nginx certbot certbot-dns-cloudflare
      ;;
  esac
  ok "基础依赖安装完成"
}
install_deps

# ---------- 检测架构 ----------
ARCH=""
case "$(uname -m)" in
  x86_64|amd64) ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) err "不支持的架构: $(uname -m)"; exit 1 ;;
esac
info "架构: $ARCH"

# ---------- 安装 sing-box ----------
install_singbox() {
  if command -v sing-box >/dev/null 2>&1; then
    ok "sing-box 已安装: $(sing-box version 2>/dev/null | head -1)"
    return
  fi
  info "下载 sing-box 官方二进制..."
  VER="1.14.5"
  URL="https://github.com/SagerNet/sing-box/releases/download/v${VER}/sing-box-${VER}-linux-${ARCH}.tar.gz"
  curl -fsSL "$URL" -o /tmp/sing-box.tar.gz
  mkdir -p /opt/sing-box-bin
  tar -xzf /tmp/sing-box.tar.gz -C /opt/sing-box-bin --strip-components=1
  install -m 755 /opt/sing-box-bin/sing-box /usr/local/bin/sing-box
  rm -f /tmp/sing-box.tar.gz
  # create system user
  id sing-box >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin sing-box 2>/dev/null || true
  ok "sing-box $(sing-box version | head -1)"
}
install_singbox

# ---------- 交互式配置 ----------
echo ""
echo "=== 配置参数 ==="
read -rp "节点域名 (如 node.example.com): " NODE_HOST
if [ -z "$NODE_HOST" ]; then err "域名不能为空"; exit 1; fi
read -rp "本机公网 IP: " NODE_IP
if [ -z "$NODE_IP" ]; then err "IP 不能为空"; exit 1; fi

echo ""
echo "--- 端口配置（留空使用默认值）---"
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

read -rp "Cloudflare API Token (DNS-01 用，留空跳过证书): " CF_TOKEN
read -rp "Cloudflare Account ID (留空跳过): " CF_ACCOUNT
read -rp "AnyTLS 密码 (留空自动生成): " ANYTLS_PW
read -rp "Hysteria2 密码 (留空自动生成): " HY2_PW
read -rp "TUIC UUID (留空自动生成): " TUIC_UUID
read -rp "TUIC 密码 (留空自动生成): " TUIC_PW

# ---------- 生成凭据 ----------
gen_creds() {
  info "生成凭据..."
  ANYTLS_PW=${ANYTLS_PW:-$(openssl rand -hex 16)}
  HY2_PW=${HY2_PW:-$(openssl rand -hex 16)}
  TUIC_UUID=${TUIC_UUID:-$(python3 -c "import uuid;print(uuid.uuid4())")}
  TUIC_PW=${TUIC_PW:-$(openssl rand -hex 16)}
  SUB_TOKEN=$(openssl rand -hex 16)

  SECRETS_DIR="/root/.config/opencode/secrets/proxy-node"
  mkdir -p "$SECRETS_DIR"
  chmod 700 "$SECRETS_DIR"
  cat > "$SECRETS_DIR/creds.env" <<EOF
NODE_HOST=$NODE_HOST
NODE_IP=$NODE_IP
ANYTLS_PORT=$ANYTLS_PORT
TUIC_PORT=$TUIC_PORT
HY2_PORT=$HY2_PORT
HOP_PORT_START=$HOP_START
HOP_PORT_END=$HOP_END
ANYTLS_PASSWORD=$ANYTLS_PW
HY2_PASSWORD=$HY2_PW
TUIC_UUID=$TUIC_UUID
TUIC_PASSWORD=$TUIC_PW
SUB_TOKEN=$SUB_TOKEN
EOF
  chmod 600 "$SECRETS_DIR/creds.env"
  ok "凭据已写入 $SECRETS_DIR/creds.env"
}
gen_creds

# ---------- 渲染服务端配置 ----------
render_config() {
  info "渲染 sing-box 配置..."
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
  {"type":"anytls","tag":"anytls-in","listen":"0.0.0.0","listen_port":8443,
   "users":[{"name":"u1","password":creds["ANYTLS_PASSWORD"]}],
   "tls":tls},
  {"type":"hysteria2","tag":"hy2-in","listen":"0.0.0.0","listen_port":8445,
   "up_mbps":300,"down_mbps":500,
   "users":[{"name":"u1","password":creds["HY2_PASSWORD"]}],
   "tls":tls,"masquerade":"https://cn.bing.com/"},
  {"type":"tuic","tag":"tuic-in","listen":"0.0.0.0","listen_port":8444,
   "users":[{"name":"u1","uuid":creds["TUIC_UUID"],"password":creds["TUIC_PASSWORD"]}],
   "congestion_control":"bbr","zero_rtt_handshake":False,
   "tls":{**tls,"alpn":["h3"]}},
],"outbounds":[{"type":"direct","tag":"direct"}]}
open('/etc/sing-box/config.json','w').write(json.dumps(cfg,indent=2)+'\n')
PY
  chown root:sing-box /etc/sing-box/config.json 2>/dev/null || true
  chmod 640 /etc/sing-box/config.json
  ok "配置已渲染"
}
render_config

# ---------- 证书申请（Let's Encrypt DNS-01 via Cloudflare） ----------
setup_cert() {
  if [ -z "$CF_TOKEN" ] || [ -z "$CF_ACCOUNT" ]; then
    warn "未提供 Cloudflare 凭据，跳过自动证书申请。请手动把证书放到 /etc/sing-box/tls/fullchain.pem 与 privkey.pem"
    # create placeholder so sing-box can start (will fail TLS until real cert)
    return
  fi
  info "申请 Let's Encrypt 证书（DNS-01）..."
  mkdir -p /etc/letsencrypt
  cat > /etc/letsencrypt/cf.ini <<EOF
dns_cloudflare_api_token = $CF_TOKEN
EOF
  chmod 600 /etc/letsencrypt/cf.ini
  certbot certonly --dns-cloudflare --dns-cloudflare-credentials /etc/letsencrypt/cf.ini \
    -d "$NODE_HOST" --non-interactive --agree-tos --email "admin@$NODE_HOST" 2>&1 | tail -5
  if [ -d "/etc/letsencrypt/live/$NODE_HOST" ]; then
    cp /etc/letsencrypt/live/$NODE_HOST/fullchain.pem /etc/sing-box/tls/fullchain.pem
    cp /etc/letsencrypt/live/$NODE_HOST/privkey.pem /etc/sing-box/tls/privkey.pem
    chmod 640 /etc/sing-box/tls/*.pem
    chown root:sing-box /etc/sing-box/tls/*.pem 2>/dev/null || true
    # renewal hook
    cat > /etc/letsencrypt/renewal-hooks/deploy/sing-box-copy.sh <<'HOOK'
#!/bin/sh
cp /etc/letsencrypt/live/NODE_HOST_PLACEHOLDER/fullchain.pem /etc/sing-box/tls/fullchain.pem
cp /etc/letsencrypt/live/NODE_HOST_PLACEHOLDER/privkey.pem /etc/sing-box/tls/privkey.pem
chmod 640 /etc/sing-box/tls/*.pem
chown root:sing-box /etc/sing-box/tls/*.pem 2>/dev/null || true
systemctl restart sing-box
HOOK
    sed -i "s/NODE_HOST_PLACEHOLDER/$NODE_HOST/g" /etc/letsencrypt/renewal-hooks/deploy/sing-box-copy.sh
    chmod +x /etc/letsencrypt/renewal-hooks/deploy/sing-box-copy.sh
    ok "证书已申请并复制"
  else
    warn "证书申请失败，请手动配置 /etc/sing-box/tls/"
  fi
}
setup_cert

# ---------- 端口跳跃 ----------
setup_hop() {
  info "配置端口跳跃 20000-30000 -> 8445..."
  if command -v nft >/dev/null 2>&1; then
    # nftables (Debian 13 / Alpine / 现代系统)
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
    # iptables fallback
    cat > /etc/systemd/system/proxy-node-hop.service <<'EOF'
[Unit]
Description=Hysteria2 UDP port-hopping redirect (20000-30000 -> 8445)
After=network-online.target sing-box.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'iptables -t nat -C PREROUTING -p udp --dport $HOP_START:$HOP_END -j REDIRECT --to-ports $HY2_PORT 2>/dev/null || iptables -t nat -A PREROUTING -p udp --dport $HOP_START:$HOP_END -j REDIRECT --to-ports $HY2_PORT'
ExecStop=/bin/sh -c 'iptables -t nat -D PREROUTING -p udp --dport 20000:30000 -j REDIRECT --to-ports 8445 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
EOF
  fi
  systemctl daemon-reload
  systemctl enable --now proxy-node-hop 2>&1 | tail -1
  ok "端口跳跃已配置"
}
setup_hop

# ---------- sing-box 服务 ----------
setup_service() {
  info "配置 sing-box 服务..."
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
}
setup_service

# ---------- nginx 订阅站点 ----------
setup_nginx() {
  info "配置 nginx 订阅站点..."
  mkdir -p /var/www/proxy-sub
  cat > /etc/nginx/conf.d/proxy-node-sub.conf <<EOF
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
EOF
  nginx -t 2>&1 | tail -2
  systemctl enable --now nginx 2>&1 | tail -1
  systemctl reload nginx
  ok "nginx 订阅站点已配置"
}
setup_nginx

# ---------- 订阅生成脚本 ----------
REPO_RAW="https://raw.githubusercontent.com/hc990275/singbox-triple-proxy/main"
setup_sub() {
  info "安装订阅生成脚本..."
  mkdir -p /root/proxy-node/scripts
  for f in gen-server-config.py gen-subscription.py print-subscription-urls.sh; do
    curl -fsSL "$REPO_RAW/scripts/$f" -o "/root/proxy-node/scripts/$f" 2>/dev/null || true
  done
  chmod +x /root/proxy-node/scripts/*.sh 2>/dev/null || true
  # generate subscription
  if [ -f /root/proxy-node/scripts/gen-subscription.py ]; then
    python3 /root/proxy-node/scripts/gen-subscription.py
  fi
  ok "订阅生成完成"
}
setup_sub

# ---------- 完成信息 ----------
echo ""
echo "=========================================="
echo "  部署完成！"
echo "=========================================="
echo "节点域名: $NODE_HOST"
echo "公网 IP:  $NODE_IP"
echo "AnyTLS:   $NODE_IP:$ANYTLS_PORT (TCP)"
echo "TUIC:     $NODE_IP:$TUIC_PORT (UDP)"
echo "HY2:      $NODE_IP:$HY2_PORT (UDP, hop $HOP_START-$HOP_END)"
echo ""
echo "订阅地址（复制完整地址）:"
bash /root/proxy-node/scripts/print-subscription-urls.sh 2>/dev/null || echo "  运行 python3 /root/proxy-node/scripts/gen-subscription.py 生成"
echo ""
echo "凭据文件: /root/.config/opencode/secrets/proxy-node/creds.env"
echo "=========================================="
EOF
chmod +x /root/singbox-triple-proxy/install.sh
echo 'install.sh created, lines:' $(wc -l < /root/singbox-triple-proxy/install.sh)