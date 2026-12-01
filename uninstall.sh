#!/usr/bin/env bash
# ==============================================================================
# singbox-triple-proxy — 卸载脚本
# 停止服务、删除配置、清理凭据、移除订阅站点
# ==============================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }

if [ "$(id -u)" -ne 0 ]; then echo "请以 root 身份运行"; exit 1; fi

echo "=== 卸载 singbox-triple-proxy ==="
read -rp "确认卸载？这将停止服务并删除配置 (y/N): " confirm
if [ "$confirm" != "y" ] && [ "$confirm" != "Y" ]; then
  echo "已取消"; exit 0
fi

# 停止服务
if command -v systemctl >/dev/null 2>&1; then
  systemctl stop sing-box proxy-node-hop 2>/dev/null || true
  systemctl disable sing-box proxy-node-hop 2>/dev/null || true
elif command -v rc-service >/dev/null 2>&1; then
  rc-service sing-box stop 2>/dev/null || true
  rc-service proxy-node-hop stop 2>/dev/null || true
  rc-update del sing-box default 2>/dev/null || true
  rc-update del proxy-node-hop default 2>/dev/null || true
fi

# 停止 nginx（仅当没有其他站点时；这里只删配置）
rm -f /etc/nginx/conf.d/proxy-node-sub.conf
rm -f /etc/nginx/http.d/proxy-node-sub.conf

# 删除服务文件
rm -f /etc/systemd/system/sing-box.service
rm -f /etc/systemd/system/proxy-node-hop.service
rm -f /etc/init.d/sing-box
rm -f /etc/init.d/proxy-node-hop

# 删除 sing-box 配置和证书
rm -rf /etc/sing-box
rm -rf /opt/sing-box-bin
rm -f /var/log/sing-box.log

# 清理端口跳跃的 nft 规则表（如有）
if command -v nft >/dev/null 2>&1; then
  nft delete table inet proxyhop 2>/dev/null || true
fi

# 删除订阅站点
rm -rf /var/www/proxy-sub

# 删除凭据
rm -rf /root/.config/opencode/secrets/proxy-node

# 删除脚本
rm -rf /root/proxy-node

# 重载
mkdir -p /etc/nginx/conf.d /etc/nginx/http.d 2>/dev/null || true
if command -v systemctl >/dev/null 2>&1; then
  systemctl daemon-reload 2>/dev/null || true
fi
if command -v nginx >/dev/null 2>&1; then
  nginx -t 2>/dev/null && (systemctl reload nginx 2>/dev/null || rc-service nginx restart 2>/dev/null || true)
fi

echo ""
echo "=== 卸载完成 ==="
echo "已删除：sing-box 服务、配置、证书、订阅站点、凭据、脚本"
echo "注意：nginx 服务本身未卸载，其他站点不受影响"
echo "注意：certbot 证书（如有）保留在 /etc/letsencrypt/，可手动清理"