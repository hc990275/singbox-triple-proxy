# singbox-triple-proxy v1.3.6

sing-box 三协议代理一键部署：**AnyTLS (TCP) + TUIC v5 (UDP) + Hysteria2 (UDP + 端口跳跃)**，附 nginx 明文 HTTP 订阅分发（Clash / mihomo / sing-box / v2rayN）。

- 端口全部交互设置，**留空 = 不启用该协议**
- 公网 IP 自动获取，密码/UUID/订阅 token 自动生成
- 域名可留空：无域名时用 IP 作 host + 自签证书（订阅内 `skip-cert-verify: true`）
- 支持 Debian/Ubuntu（apt）、RHEL/CentOS/Rocky（dnf/yum）、Alpine（apk + OpenRC，自动选 musl 二进制）、Arch（pacman）
- 重复执行会自动停止并替换旧服务（幂等）

## 一键安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/hc990275/singbox-triple-proxy/main/install.sh)
```

或 wget：

```bash
bash <(wget -qO- https://raw.githubusercontent.com/hc990275/singbox-triple-proxy/main/install.sh)
```

安装过程会依次询问：

| 询问项 | 说明 |
|---|---|
| 节点域名 | 留空 = 用公网 IP 作 host，自签证书 |
| AnyTLS 端口 | 留空 = 不启用 |
| TUIC 端口 | 留空 = 不启用 |
| Hysteria2 端口 | 留空 = 不启用 |
| HY2 端口跳跃范围 | 留空 = 不开跳跃，如 `20000-30000` |
| 订阅站点 HTTP 端口 | 回车默认 80 |
| Cloudflare API Token / Account ID | 仅当填了域名时询问，留空 = 自签证书 |

安装结束会直接打印订阅地址（明文 HTTP，IP + 端口形式），并对本机做一次 curl 自检。

## 订阅地址

```
http://<IP>/<TOKEN>/clash.yaml        # 80 端口
http://<IP>:<PORT>/<TOKEN>/mihomo.yaml # 自定义订阅端口
http://<IP>:<PORT>/<TOKEN>/singbox.json
http://<IP>:<PORT>/<TOKEN>/v2ray.txt   # base64 节点链接
```

- 只输出**实际启用**的协议节点；未填跳跃范围时不会出现 `ports` / `mport`
- 也可随时运行 `bash /root/proxy-node/scripts/print-subscription-urls.sh` 重新打印
- 重新生成：`python3 /root/proxy-node/scripts/gen-subscription.py`

## 卸载

```bash
bash /root/proxy-node/uninstall.sh
```

会停止并移除 sing-box / 端口跳跃服务（systemd 或 OpenRC）、删除 `/etc/sing-box`、`/var/www/proxy-sub`、nginx 站点配置、nft 跳跃表和凭据文件。nginx 与 certbot 本身不卸载。

## 端口分配（安装时可自定义）

| 协议 | 传输 | 默认 | 监听 | 备注 |
|---|---|---|---|---|
| AnyTLS | TCP | 无（需填写） | 0.0.0.0 | TLS + 密码 |
| TUIC v5 | UDP | 无（需填写） | 0.0.0.0 | TLS + UUID/密码，ALPN h3 |
| Hysteria2 | UDP | 无（需填写） | 0.0.0.0 | TLS + 密码 |
| HY2 端口跳跃 | UDP | 可选 | — | REDIRECT → HY2 端口 |
| 订阅 (nginx) | TCP | 80 | 0.0.0.0 | 随机 32 位 token 路径 |

## 云端防火墙 / NAT

需在云安全组或 NAT 网关放行：

- TCP 22（SSH）
- TCP 订阅端口（默认 80）
- 各协议实际使用的 TCP / UDP 端口
- UDP 跳跃范围（若启用）

NAT 小鸡必须先把上述端口映射到本机，否则服务正常但外网连不上。

## 文件位置

| 路径 | 内容 |
|---|---|
| `/usr/local/bin/sing-box` | sing-box 1.14.5 二进制 |
| `/etc/sing-box/config.json` | 服务端配置（按启用协议渲染） |
| `/etc/sing-box/tls/` | 证书（LE 或自签） |
| `/var/www/proxy-sub/<TOKEN>/` | 订阅文件（640，属组为 nginx 运行组） |
| `/root/.config/opencode/secrets/proxy-node/creds.env` | 凭据（600，不入库） |
| `/root/proxy-node/` | 生成的配置/订阅脚本与卸载脚本 |

## 安全说明

- 订阅为明文 HTTP：token 即访问凭据，路径泄露等于凭据泄露，建议只在可信网络使用或自行加 TLS 反代
- 订阅文件含真实密码，目录权限 640，仅 nginx 组可读
- 自签证书模式必须 `skip-cert-verify: true`；有域名并申请到 LE 证书时为 `false`
- 密码轮换：更新 `creds.env` → 重新渲染配置 → `sing-box check` → 重启 sing-box → 重跑订阅生成
