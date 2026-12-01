# singbox-triple-proxy v1.3.1

sing-box 三协议代理一键部署：**AnyTLS (8443/tcp) + TUIC v5 (8444/udp) + Hysteria2 (8445/udp + 端口跳跃 20000-30000)**，附 nginx 订阅分发（clash/mihomo/sing-box/v2rayN）。

- 节点域名：`node.example.com`（DNS only，A 记录指向本机公网 IP）
- 服务端：sing-box 1.14.5（官方 tar，systemd 托管）
- 证书：Let's Encrypt（DNS-01，Cloudflare），自动续期
- 订阅：nginx 443，按 SNI 分发，随机 token 路径

## 一键安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/hc990275/singbox-triple-proxy/main/install.sh)
```

或 wget：

```bash
bash <(wget -qO- https://raw.githubusercontent.com/hc990275/singbox-triple-proxy/main/install.sh)
```

安装过程中会交互式询问：节点域名、公网 IP、Cloudflare API Token、Account ID、各协议密码（留空自动生成）。

## 手动安装（分步）

### 1. 安装依赖

**Debian/Ubuntu:**
```bash
apt-get update && apt-get install -y curl wget git python3 openssl iptables iproute2 nginx certbot python3-certbot-dns-cloudflare
```

**RHEL/CentOS/Rocky/AlmaLinux:**
```bash
dnf install -y curl wget git python3 openssl iptables iproute nginx certbot python3-certbot-dns-cloudflare
```

**Alpine:**
```bash
apk add --no-cache curl wget git python3 openssl iptables iproute2 nginx certbot certbot-dns-cloudflare
```

**Arch:**
```bash
pacman -Sy --noconfirm curl wget git python openssl iptables iproute2 nginx certbot certbot-dns-cloudflare
```

### 2. 安装 sing-box

```bash
curl -fsSL https://github.com/SagerNet/sing-box/releases/download/v1.14.5/sing-box-1.14.5-linux-$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/').tar.gz -o /tmp/sb.tar.gz
mkdir -p /opt/sing-box-bin
tar -xzf /tmp/sb.tar.gz -C /opt/sing-box-bin --strip-components=1
install -m 755 /opt/sing-box-bin/sing-box /usr/local/bin/sing-box
id sing-box >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin sing-box
```

### 3. 生成凭据

```bash
mkdir -p /root/.config/opencode/secrets/proxy-node
chmod 700 /root/.config/opencode/secrets/proxy-node
cat > /root/.config/opencode/secrets/proxy-node/creds.env <<EOF
NODE_HOST=node.example.com
NODE_IP=YOUR_PUBLIC_IP
ANYTLS_PASSWORD=$(openssl rand -hex 16)
HY2_PASSWORD=$(openssl rand -hex 16)
TUIC_UUID=$(python3 -c "import uuid;print(uuid.uuid4())")
TUIC_PASSWORD=$(openssl rand -hex 16)
SUB_TOKEN=$(openssl rand -hex 16)
EOF
chmod 600 /root/.config/opencode/secrets/proxy-node/creds.env
```

### 4. 申请证书

**有域名**（推荐）：Let's Encrypt DNS-01 via Cloudflare 或 HTTP-01

**无域名**：安装脚本自动生成自签证书（IP 模式），订阅里 `skip-cert-verify: true`

```bash
mkdir -p /etc/letsencrypt
cat > /etc/letsencrypt/cf.ini <<EOF
dns_cloudflare_api_token = YOUR_CF_API_TOKEN
EOF
chmod 600 /etc/letsencrypt/cf.ini
certbot certonly --dns-cloudflare --dns-cloudflare-credentials /etc/letsencrypt/cf.ini \
  -d node.example.com --non-interactive --agree-tos --email admin@node.example.com
mkdir -p /etc/sing-box/tls
cp /etc/letsencrypt/live/node.example.com/fullchain.pem /etc/sing-box/tls/fullchain.pem
cp /etc/letsencrypt/live/node.example.com/privkey.pem /etc/sing-box/tls/privkey.pem
chmod 640 /etc/sing-box/tls/*.pem
chown root:sing-box /etc/sing-box/tls/*.pem
```

### 5. 渲染配置 + 启动服务

```bash
python3 /root/proxy-node/scripts/gen-server-config.py
sing-box check -C /etc/sing-box
systemctl enable --now sing-box
```

### 6. 端口跳跃

```bash
# nftables (Debian 13 / Alpine / 现代系统)
nft add table inet proxyhop 2>/dev/null || true
nft add chain inet proxyhop prerouting { type nat hook prerouting priority -100 \; } 2>/dev/null || true
nft add rule inet proxyhop prerouting udp dport 20000-30000 redirect to :8445 2>/dev/null || true
```

### 7. 订阅站点 + 生成订阅

```bash
mkdir -p /var/www/proxy-sub
# nginx conf: server_name node.example.com; root /var/www/proxy-sub; location ~ "^/[0-9a-f]{32}/[A-Za-z0-9._-]+$"
python3 /root/proxy-node/scripts/gen-subscription.py
```

### 8. 订阅地址

```bash
bash /root/proxy-node/scripts/print-subscription-urls.sh
```

输出形如：
```
https://node.example.com/<TOKEN>/clash.yaml
https://node.example.com/<TOKEN>/mihomo.yaml
https://node.example.com/<TOKEN>/singbox.json
https://node.example.com/<TOKEN>/v2ray.txt
```

## 端口分配（安装时可自定义，留空不开该协议）

| 协议 | 传输 | 端口 | 监听 | 备注 |
|---|---|---|---|---|
| AnyTLS | TCP | 8443（可改） | 0.0.0.0 | TLS + 密码认证 |
| TUIC v5 | UDP | 8444（可改） | 0.0.0.0 | TLS + UUID/密码，ALPN h3 |
| Hysteria2 | UDP | 8445（可改） | 0.0.0.0 | TLS + 密码 |
| HY2 端口跳跃 | UDP | 20000-30000（可改） | — | REDIRECT → HY2 端口 |
| 订阅 (nginx) | TCP | 443 | 0.0.0.0 | 按 SNI 分流 |

## 云端防火墙

需要在云服务商安全列表/NSG 放行：

- TCP 22（SSH）
- TCP 80 / 443（nginx 订阅）
- TCP 8443（AnyTLS）
- UDP 8444（TUIC）
- UDP 8445（HY2）
- UDP 20000-30000（HY2 跳跃）

## 安全说明

- 证书为公网可信 LE 证书，订阅内 `skip-cert-verify: false`
- 订阅文件含真实密码，只允许通过随机 token 路径访问
- `node.example.com` 必须保持 DNS only（开启 Cloudflare 代理会导致 TCP/UDP 代理不可用）
- 密码轮换：更新 `creds.env` → 重新渲染配置 → `sing-box check` + `systemctl restart sing-box` → 重跑订阅生成脚本

## 云服务商说明

- **Oracle Cloud**：安全列表默认放行所有协议（`proto all`），端口跳跃规则自动生效
- **AWS/Azure/GCP**：需要在 Security Group / NSG 中手动放行上述端口
- **NAT 小鸡**：需要 NAT 网关映射上述端口，否则外部无法连入代理
EOF
echo 'README written, lines:' $(wc -l < /root/singbox-triple-proxy/README.md)