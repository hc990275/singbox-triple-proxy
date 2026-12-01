#!/usr/bin/env bash
# ==============================================================================
# singbox-triple-proxy — 一键部署脚本（v1.3.6）
# sing-box 三协议代理（AnyTLS / TUIC / Hysteria2 + 端口跳跃）+ nginx 订阅分发
#
# 协议端口留空 = 不启用该协议；填端口号 = 启用
# 公网 IP 自动获取，密码自动生成，域名/CF 凭据可跳过
# 支持：Debian/Ubuntu (apt), RHEL/CentOS/Rocky (yum/dnf), Alpine (apk/OpenRC), Arch (pacman)
#
# 安装方式：
#   bash <(curl -fsSL https://raw.githubusercontent.com/hc990275/singbox-triple-proxy/main/install.sh)
#   bash <(wget -qO- https://raw.githubusercontent.com/hc990275/singbox-triple-proxy/main/install.sh)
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

# ---------- 停止已有服务 ----------
stop_existing() {
  info "停止已有代理服务（如有）..."
  if command -v systemctl >/dev/null 2>&1; then
    systemctl stop sing-box proxy-node-hop 2>/dev/null || true
  fi
  if command -v rc-service >/dev/null 2>&1; then
    rc-service sing-box stop 2>/dev/null || true
    rc-service proxy-node-hop stop 2>/dev/null || true
  fi
  if pgrep -x sing-box >/dev/null 2>&1; then
    pkill -x sing-box 2>/dev/null || true
    sleep 1
  fi
  ok "已有服务已停止"
}
stop_existing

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

# ---------- 安装 sing-box（自动选 musl/glibc，验证可执行） ----------
if command -v sing-box >/dev/null 2>&1 && sing-box version >/dev/null 2>&1; then
  ok "sing-box 已安装并可用: $(sing-box version | head -1)"
else
  rm -f /usr/local/bin/sing-box /opt/sing-box-bin/sing-box
  info "下载 sing-box 1.14.5..."
  MUSL=""
  if [ "$PKG_MANAGER" = "apk" ]; then MUSL="-musl"; fi
  URL="https://github.com/SagerNet/sing-box/releases/download/v1.14.5/sing-box-1.14.5-linux-${ARCH}${MUSL}.tar.gz"
  if ! curl -fsSL --head "$URL" >/dev/null 2>&1; then
    warn "musl 二进制不可用，尝试 glibc 版本"
    MUSL=""
    URL="https://github.com/SagerNet/sing-box/releases/download/v1.14.5/sing-box-1.14.5-linux-${ARCH}.tar.gz"
  fi
  curl -fsSL "$URL" -o /tmp/sb.tar.gz
  mkdir -p /opt/sing-box-bin
  tar -xzf /tmp/sb.tar.gz -C /opt/sing-box-bin --strip-components=1
  install -m 755 /opt/sing-box-bin/sing-box /usr/local/bin/sing-box
  rm -f /tmp/sb.tar.gz
  if command -v useradd >/dev/null 2>&1; then
    id sing-box >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin sing-box 2>/dev/null || true
  else
    addgroup -S sing-box 2>/dev/null || true
    adduser -S -D -H -G sing-box sing-box 2>/dev/null || true
  fi
  if sing-box version >/dev/null 2>&1; then
    ok "sing-box $(sing-box version | head -1)"
  else
    err "sing-box 安装后无法运行，请检查架构/系统兼容性"
    exit 1
  fi
fi

# ---------- 交互式配置 ----------
echo ""
echo "=== 配置参数（留空 = 不启用该协议 / 自动）==="
read -rp "节点域名 (如 node.example.com，无域名直接回车): " NODE_HOST
read -rp "AnyTLS 端口 [留空不开，回车跳过]: " ANYTLS_PORT
read -rp "TUIC 端口 [留空不开，回车跳过]: " TUIC_PORT
read -rp "Hysteria2 端口 [留空不开，回车跳过]: " HY2_PORT
read -rp "HY2 端口跳跃范围 [留空不开，如 20000-30000]: " HOP_RANGE
read -rp "订阅站点 HTTP 端口 [默认 80]: " SUB_PORT
SUB_PORT=${SUB_PORT:-80}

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

# HOP_RANGE 处理：空 -> 不配跳跃；单端口 -> start=end
HOP_START=""
HOP_END=""
if [ -n "$HOP_RANGE" ]; then
  if echo "$HOP_RANGE" | grep -q '-'; then
    HOP_START=${HOP_RANGE%-*}
    HOP_END=${HOP_RANGE#*-}
  else
    HOP_START=$HOP_RANGE
    HOP_END=$HOP_RANGE
  fi
fi

# ---------- 生成凭据 ----------
SECRETS_DIR="/root/.config/opencode/secrets/proxy-node"
mkdir -p "$SECRETS_DIR"; chmod 700 "$SECRETS_DIR"
{
  echo "NODE_HOST=$NODE_HOST"
  echo "NODE_IP=$NODE_IP"
  [ -n "$ANYTLS_PORT" ] && echo "ANYTLS_PORT=$ANYTLS_PORT"
  [ -n "$TUIC_PORT" ] && echo "TUIC_PORT=$TUIC_PORT"
  [ -n "$HY2_PORT" ] && echo "HY2_PORT=$HY2_PORT"
  [ -n "$HOP_START" ] && { echo "HOP_PORT_START=$HOP_START"; echo "HOP_PORT_END=$HOP_END"; }
  echo "CERT_MODE=$CERT_MODE"
  echo "ANYTLS_PASSWORD=$ANYTLS_PW"
  echo "HY2_PASSWORD=$HY2_PW"
  echo "TUIC_UUID=$TUIC_UUID"
  echo "TUIC_PASSWORD=$TUIC_PW"
  echo "SUB_PORT=$SUB_PORT"
  echo "SUB_TOKEN=$SUB_TOKEN"
} > "$SECRETS_DIR/creds.env"
chmod 600 "$SECRETS_DIR/creds.env"

if ! grep -qE '^(ANYTLS_PORT|TUIC_PORT|HY2_PORT)=' "$SECRETS_DIR/creds.env"; then
  err "至少启用一个协议（填一个端口）"; exit 1
fi
ok "凭据已生成（启用协议数: $(grep -cE '^(ANYTLS_PORT|TUIC_PORT|HY2_PORT)=' "$SECRETS_DIR/creds.env")）"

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
inbounds=[]
if creds.get("ANYTLS_PORT"):
    inbounds.append({"type":"anytls","tag":"anytls-in","listen":"0.0.0.0","listen_port":int(creds["ANYTLS_PORT"]),
     "users":[{"name":"u1","password":creds["ANYTLS_PASSWORD"]}],
     "tls":tls})
if creds.get("HY2_PORT"):
    inbounds.append({"type":"hysteria2","tag":"hy2-in","listen":"0.0.0.0","listen_port":int(creds["HY2_PORT"]),
     "up_mbps":300,"down_mbps":500,"users":[{"name":"u1","password":creds["HY2_PASSWORD"]}],
     "tls":tls,"masquerade":"https://cn.bing.com/"})
if creds.get("TUIC_PORT"):
    inbounds.append({"type":"tuic","tag":"tuic-in","listen":"0.0.0.0","listen_port":int(creds["TUIC_PORT"]),
     "users":[{"name":"u1","uuid":creds["TUIC_UUID"],"password":creds["TUIC_PASSWORD"]}],
     "congestion_control":"bbr","zero_rtt_handshake":False,
     "tls":{**tls,"alpn":["h3"]}})
cfg={"log":{"level":"warn","timestamp":True},"inbounds":inbounds,
     "outbounds":[{"type":"direct","tag":"direct"}]}
open('/etc/sing-box/config.json','w').write(json.dumps(cfg,ensure_ascii=False,indent=2)+'\n')
PY
chmod 640 /etc/sing-box/config.json
id sing-box >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin sing-box 2>/dev/null || true
addgroup -S sing-box 2>/dev/null || true
adduser -S -D -H -G sing-box sing-box 2>/dev/null || true
chown root:sing-box /etc/sing-box/config.json 2>/dev/null || true
ok "配置已渲染"

# ---------- 证书 ----------
if [ "$CERT_MODE" = "le" ]; then
  info "申请 Let's Encrypt 证书（DNS-01）..."
  mkdir -p /etc/letsencrypt
  printf 'dns_cloudflare_api_token = %s\n' "$CF_TOKEN" > /etc/letsencrypt/cf.ini
  chmod 600 /etc/letsencrypt/cf.ini
  certbot certonly --dns-cloudflare --dns-cloudflare-credentials /etc/letsencrypt/cf.ini \
    -d "$NODE_HOST" --non-interactive --agree-tos --email "admin@${NODE_HOST}" 2>&1 | tail -3 || true
  if [ -d "/etc/letsencrypt/live/$NODE_HOST" ]; then
    cp /etc/letsencrypt/live/$NODE_HOST/fullchain.pem /etc/sing-box/tls/fullchain.pem
    cp /etc/letsencrypt/live/$NODE_HOST/privkey.pem /etc/sing-box/tls/privkey.pem
    chmod 640 /etc/sing-box/tls/*.pem
    chown root:sing-box /etc/sing-box/tls/*.pem 2>/dev/null || true
    mkdir -p /etc/letsencrypt/renewal-hooks/deploy
    cat > /etc/letsencrypt/renewal-hooks/deploy/sing-box-copy.sh <<HOOK
#!/bin/sh
cp /etc/letsencrypt/live/$NODE_HOST/fullchain.pem /etc/sing-box/tls/fullchain.pem
cp /etc/letsencrypt/live/$NODE_HOST/privkey.pem /etc/sing-box/tls/privkey.pem
chmod 640 /etc/sing-box/tls/*.pem
chown root:sing-box /etc/sing-box/tls/*.pem 2>/dev/null || true
systemctl restart sing-box 2>/dev/null || rc-service sing-box restart 2>/dev/null || true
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
  sed -i '/^CERT_MODE=/d' "$SECRETS_DIR/creds.env"
  echo "CERT_MODE=selfsigned" >> "$SECRETS_DIR/creds.env"
  ok "自签证书已生成（IP 模式）"
fi

# ---------- 端口跳跃（仅 HY2 启用时） ----------
if grep -q '^HY2_PORT=' "$SECRETS_DIR/creds.env" && [ -n "${HOP_START:-}" ] && [ -n "${HOP_END:-}" ]; then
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
  # OpenRC hop service (Alpine)
  if command -v rc-service >/dev/null 2>&1 && ! command -v systemctl >/dev/null 2>&1; then
    cat > /etc/init.d/proxy-node-hop <<INITEOF
#!/sbin/openrc-run
name="proxy-node-hop"
description="HY2 UDP port-hopping redirect"
depend() { need net; after sing-box; }
start() {
  nft add table inet proxyhop 2>/dev/null || true
  nft add chain inet proxyhop prerouting { type nat hook prerouting priority -100 \; } 2>/dev/null || true
  nft add rule inet proxyhop prerouting udp dport $HOP_START-$HOP_END redirect to :$HY2_PORT 2>/dev/null || true
  eend 0
}
stop() {
  nft delete table inet proxyhop 2>/dev/null || true
  eend 0
}
INITEOF
    chmod +x /etc/init.d/proxy-node-hop
    rc-update add proxy-node-hop default 2>&1 | tail -1 || true
    rc-service proxy-node-hop start 2>&1 | tail -2 || true
  fi
  if command -v systemctl >/dev/null 2>&1; then
    mkdir -p /etc/systemd/system
    systemctl daemon-reload
    systemctl enable --now proxy-node-hop 2>&1 | tail -1 || true
  fi
  ok "端口跳跃已配置"
else
  info "HY2 或跳跃范围未启用，跳过端口跳跃"
fi

# ---------- sing-box 服务（systemd 或 openrc） ----------
if command -v systemctl >/dev/null 2>&1; then
  mkdir -p /etc/systemd/system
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
  if ! sing-box check -c /etc/sing-box/config.json 2>&1 | tail -5; then
    err "sing-box 配置检查失败，已中止启动"
    exit 1
  fi
  systemctl enable --now sing-box || true
  sleep 2
  if systemctl is-active --quiet sing-box; then
    ok "sing-box 服务已启动 (systemd)"
  else
    err "sing-box 启动失败，请检查日志: journalctl -u sing-box -n 20"
    exit 1
  fi
elif command -v rc-service >/dev/null 2>&1; then
  if ! sing-box check -c /etc/sing-box/config.json 2>&1 | tail -5; then
    err "sing-box 配置检查失败，已中止启动"
    exit 1
  fi
  # Alpine/OpenRC: create log file with proper ownership first
  mkdir -p /var/log
  touch /var/log/sing-box.log
  chown sing-box:sing-box /var/log/sing-box.log 2>/dev/null || true
  chmod 644 /var/log/sing-box.log
  cat > /etc/init.d/sing-box <<'INITEOF'
#!/sbin/openrc-run
name="sing-box"
description="sing-box proxy service"
command="/usr/local/bin/sing-box"
command_args="run -c /etc/sing-box/config.json"
command_user="sing-box"
command_background=true
pidfile="/run/sing-box.pid"
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.log"
depend() { need net; after firewall; }
INITEOF
  chmod +x /etc/init.d/sing-box
  rc-update add sing-box default 2>&1 | tail -1 || true
  rc-service sing-box start 2>&1 | tail -2 || true
  if rc-service sing-box status 2>&1 | grep -q started; then
    ok "sing-box 服务已启动 (OpenRC)"
  else
    err "sing-box 启动失败，请检查日志: cat /var/log/sing-box.log"
    exit 1
  fi
else
  err "未检测到 systemd 或 OpenRC"; exit 1
fi

# ---------- nginx 订阅站点 ----------
mkdir -p /var/www/proxy-sub
# Alpine 默认只 include /etc/nginx/http.d/，Debian/RHEL 用 conf.d
NGINX_CONF_DIR=""
if [ -f /etc/nginx/nginx.conf ]; then
  for d in /etc/nginx/http.d /etc/nginx/conf.d /etc/nginx/sites-enabled; do
    if grep -q "include ${d}/" /etc/nginx/nginx.conf 2>/dev/null; then NGINX_CONF_DIR="$d"; break; fi
  done
fi
if [ -z "$NGINX_CONF_DIR" ]; then
  if [ -d /etc/nginx/http.d ]; then NGINX_CONF_DIR=/etc/nginx/http.d; else NGINX_CONF_DIR=/etc/nginx/conf.d; fi
  warn "nginx.conf 未包含配置目录，尝试写入 $NGINX_CONF_DIR 并插入 include"
  mkdir -p "$NGINX_CONF_DIR"
  if [ -f /etc/nginx/nginx.conf ]; then
    sed -i "s#^http {#http {\n    include ${NGINX_CONF_DIR}/*.conf;#" /etc/nginx/nginx.conf 2>/dev/null || true
  fi
fi
mkdir -p "$NGINX_CONF_DIR"
NGINX_SITE="$NGINX_CONF_DIR/proxy-node-sub.conf"
cat > "$NGINX_SITE" <<NGEOF
server {
    listen ${SUB_PORT};
    server_name _;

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
if ! nginx -t 2>&1 | tail -5; then
  warn "nginx 配置检查失败，请检查上面的错误信息"
fi
if command -v rc-service >/dev/null 2>&1 && ! command -v systemctl >/dev/null 2>&1; then
  rc-update add nginx default 2>&1 | tail -1 || true
  rc-service nginx start 2>&1 | tail -2 || rc-service nginx restart 2>&1 | tail -2 || true
else
  systemctl enable --now nginx 2>&1 | tail -1 || true
  systemctl reload nginx 2>/dev/null || systemctl restart nginx 2>/dev/null || true
fi
# 订阅目录交给 nginx 用户组，避免 403
chmod 755 /var/www/proxy-sub
ok "nginx 订阅站点已配置（$NGINX_SITE，端口 $SUB_PORT）"

# ---------- 订阅生成脚本 ----------
mkdir -p /root/proxy-node/scripts
REPO_RAW="https://raw.githubusercontent.com/hc990275/singbox-triple-proxy/main"
for f in gen-server-config.py gen-subscription.py print-subscription-urls.sh; do
  curl -fsSL "$REPO_RAW/scripts/$f" -o "/root/proxy-node/scripts/$f" 2>/dev/null || true
done
chmod +x /root/proxy-node/scripts/*.sh 2>/dev/null || true
if [ -f /root/proxy-node/scripts/gen-subscription.py ]; then
  python3 /root/proxy-node/scripts/gen-subscription.py || warn "订阅生成失败，请稍后手动运行"
fi
ok "订阅生成完成"

# ---------- 卸载脚本 ----------
if [ ! -f /root/proxy-node/uninstall.sh ]; then
  curl -fsSL "$REPO_RAW/uninstall.sh" -o /root/proxy-node/uninstall.sh 2>/dev/null || true
  chmod +x /root/proxy-node/uninstall.sh 2>/dev/null || true
fi

# ---------- 完成信息 ----------
if [ "$SUB_PORT" = "80" ]; then SUB_BASE="http://${NODE_IP}"; else SUB_BASE="http://${NODE_IP}:${SUB_PORT}"; fi
echo ""
echo "=========================================="
echo "  部署完成！"
echo "=========================================="
echo "节点 Host: $NODE_HOST"
echo "公网 IP:   $NODE_IP"
if grep -q '^ANYTLS_PORT=' "$SECRETS_DIR/creds.env"; then
  echo "AnyTLS:    $NODE_IP:$ANYTLS_PORT (TCP)"
fi
if grep -q '^TUIC_PORT=' "$SECRETS_DIR/creds.env"; then
  echo "TUIC:      $NODE_IP:$TUIC_PORT (UDP)"
fi
if grep -q '^HY2_PORT=' "$SECRETS_DIR/creds.env"; then
  if [ -n "${HOP_START:-}" ] && [ -n "${HOP_END:-}" ]; then
    echo "HY2:       $NODE_IP:$HY2_PORT (UDP, hop $HOP_START-$HOP_END)"
  else
    echo "HY2:       $NODE_IP:$HY2_PORT (UDP)"
  fi
fi
echo "证书模式:  $CERT_MODE"
echo ""
SUB_TOKEN=$(grep '^SUB_TOKEN=' "$SECRETS_DIR/creds.env" | cut -d= -f2)
if [ -n "$SUB_TOKEN" ]; then
  echo "订阅地址:"
  echo "  ${SUB_BASE}/${SUB_TOKEN}/clash.yaml"
  echo "  ${SUB_BASE}/${SUB_TOKEN}/mihomo.yaml"
  echo "  ${SUB_BASE}/${SUB_TOKEN}/singbox.json"
  echo "  ${SUB_BASE}/${SUB_TOKEN}/v2ray.txt"
  echo ""
  if curl -fsS -m 5 "http://127.0.0.1:${SUB_PORT}/${SUB_TOKEN}/clash.yaml" >/dev/null 2>&1; then
    ok "订阅自检通过（本机 127.0.0.1:${SUB_PORT}）"
  else
    warn "订阅自检失败：请确认 nginx 已启动、防火墙/安全组已放行 ${SUB_PORT} 端口"
  fi
else
  warn "未找到 SUB_TOKEN，跳过订阅地址输出"
fi
echo ""
echo "凭据文件: $SECRETS_DIR/creds.env"
echo "卸载命令: bash /root/proxy-node/uninstall.sh"
echo "=========================================="