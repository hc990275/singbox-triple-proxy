#!/usr/bin/env python3
"""Generate Clash / mihomo / sing-box / v2ray subscriptions for this node.

Reads credentials from the local secrets vault (creds.env) and writes static
files under /var/www/proxy-sub/<SUB_TOKEN>/ for nginx to serve.

Only the protocols that were actually enabled during install are emitted:
  - ANYTLS_PORT set  -> AnyTLS nodes
  - TUIC_PORT set    -> TUIC nodes
  - HY2_PORT set     -> Hysteria2 nodes
  - HOP_PORT_START/END set (and HY2 on) -> port hopping (mport / ports)

Never prints credential values; only file names, sizes and permissions.
Environment overrides (for testing): CREDS_FILE, OUT_ROOT.
"""
import base64
import json
import os
import sys
import urllib.parse
from pathlib import Path

CREDS = Path(os.environ.get("CREDS_FILE", "/root/.config/opencode/secrets/proxy-node/creds.env"))
OUT_ROOT = Path(os.environ.get("OUT_ROOT", "/var/www/proxy-sub"))

# nginx runs as a different user per distro; pick the first group that exists.
WEB_GROUPS = ("www-data", "nginx", "http", "wwwrun", "www")


def web_group() -> int:
    import grp
    for name in WEB_GROUPS:
        try:
            return grp.getgrnam(name).gr_gid
        except KeyError:
            continue
    return os.getgid()


def load_creds() -> dict:
    if not CREDS.is_file():
        sys.exit(f"missing credentials file: {CREDS}")
    out = {}
    for line in CREDS.read_text(encoding="utf-8").splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    required = ("NODE_HOST", "NODE_IP", "SUB_TOKEN")
    missing = [k for k in required if not out.get(k)]
    if missing:
        sys.exit(f"missing credential keys: {', '.join(missing)}")
    return out


def nodes(c: dict) -> list:
    """Return [(label, ip), ...] — this machine first, optional extra fleet nodes."""
    out = [(c.get("NODE_NAME") or "节点", c["NODE_IP"])]
    if c.get("TOKYO_IP"):
        out.append(("东京", c["TOKYO_IP"]))
    if c.get("SJFREE_IP"):
        out.append(("圣何塞", c["SJFREE_IP"]))
    return out


def protocols(c: dict) -> list:
    """Enabled protocols in display order: [('AnyTLS', port), ('TUIC', port), ('HY2', port)]."""
    out = []
    if c.get("ANYTLS_PORT"):
        out.append(("AnyTLS", int(c["ANYTLS_PORT"])))
    if c.get("TUIC_PORT"):
        out.append(("TUIC", int(c["TUIC_PORT"])))
    if c.get("HY2_PORT"):
        out.append(("HY2", int(c["HY2_PORT"])))
    if not out:
        sys.exit("no protocol enabled in creds.env (ANYTLS_PORT / TUIC_PORT / HY2_PORT all empty)")
    return out


def hop(c: dict):
    """(start, end) of the UDP hop range, or None when hopping is disabled."""
    start, end = c.get("HOP_PORT_START"), c.get("HOP_PORT_END")
    if start and end and c.get("HY2_PORT"):
        return int(start), int(end)
    return None


def insecure(c: dict) -> bool:
    return c.get("CERT_MODE") == "selfsigned"


def name(prefix: str, proto: str) -> str:
    return f"{prefix}-{proto}"


def yq(value) -> str:
    """JSON-encode a scalar; valid YAML and safe for special characters."""
    return json.dumps(value, ensure_ascii=False)


def build_clash(c: dict) -> str:
    host = c["NODE_HOST"]
    skip = "true" if insecure(c) else "false"
    hop_range = hop(c)
    proxies = []
    for prefix, ip in nodes(c):
        for proto, port in protocols(c):
            if proto == "AnyTLS":
                proxies += [
                    f"  - name: {yq(name(prefix, 'AnyTLS'))}",
                    "    type: anytls",
                    f"    server: {yq(ip)}",
                    f"    port: {port}",
                    f"    password: {yq(c['ANYTLS_PASSWORD'])}",
                    f"    sni: {yq(host)}",
                    "    udp: true",
                    f"    skip-cert-verify: {skip}",
                ]
            elif proto == "TUIC":
                proxies += [
                    f"  - name: {yq(name(prefix, 'TUIC'))}",
                    "    type: tuic",
                    f"    server: {yq(ip)}",
                    f"    port: {port}",
                    f"    uuid: {yq(c['TUIC_UUID'])}",
                    f"    password: {yq(c['TUIC_PASSWORD'])}",
                    f"    sni: {yq(host)}",
                    "    alpn:",
                    "      - h3",
                    "    congestion-controller: bbr",
                    "    udp-relay-mode: native",
                    f"    skip-cert-verify: {skip}",
                ]
            else:  # HY2
                node_name = name(prefix, "HY2-Hop") if hop_range else name(prefix, "HY2")
                proxies += [
                    f"  - name: {yq(node_name)}",
                    "    type: hysteria2",
                    f"    server: {yq(ip)}",
                    f"    port: {port}",
                ]
                if hop_range:
                    proxies.append(f"    ports: {hop_range[0]}-{hop_range[1]}")
                proxies += [
                    f"    password: {yq(c['HY2_PASSWORD'])}",
                    f"    sni: {yq(host)}",
                    '    up: "1000 Mbps"',
                    '    down: "1000 Mbps"',
                    f"    skip-cert-verify: {skip}",
                ]
    all_names = [name(p, "HY2-Hop" if (pr == "HY2" and hop_range) else pr)
                 for p, _ in nodes(c) for pr, _ in protocols(c)]
    lines = [
        "# Clash / mihomo / Clash Verge / ClashX Meta",
        "mixed-port: 7890",
        "allow-lan: false",
        "mode: rule",
        "log-level: info",
        "ipv6: true",
        "dns:",
        "  enable: false",
        "proxies:",
    ] + proxies + [
        "proxy-groups:",
        "  - name: Proxy",
        "    type: select",
        "    proxies:",
        "      - Auto",
    ] + [f"      - {yq(n)}" for n in all_names] + [
        "  - name: Auto",
        "    type: url-test",
        "    url: https://www.gstatic.com/generate_204",
        "    interval: 300",
        "    tolerance: 50",
        "    proxies:",
    ] + [f"      - {yq(n)}" for n in all_names] + [
        "# no geoip dependency: private ranges direct, everything else via proxy",
        "rules:",
        "  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve",
        "  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
        "  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve",
        "  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
        "  - MATCH,Proxy",
    ]
    return "\n".join(lines) + "\n"


def build_singbox(c: dict) -> str:
    host = c["NODE_HOST"]
    hop_range = hop(c)
    tls = {"enabled": True, "server_name": host, "insecure": insecure(c)}
    tags = [name(p, "HY2-Hop" if (pr == "HY2" and hop_range) else pr)
            for p, _ in nodes(c) for pr, _ in protocols(c)]
    outbounds = [
        {"type": "selector", "tag": "proxy", "outbounds": ["auto"] + tags, "default": "auto"},
        {"type": "urltest", "tag": "auto", "outbounds": tags,
         "url": "https://www.gstatic.com/generate_204", "interval": "5m", "tolerance": 50},
    ]
    for prefix, ip in nodes(c):
        for proto, port in protocols(c):
            if proto == "AnyTLS":
                outbounds.append({"type": "anytls", "tag": name(prefix, "AnyTLS"), "server": ip,
                                  "server_port": port, "password": c["ANYTLS_PASSWORD"], "tls": dict(tls)})
            elif proto == "TUIC":
                outbounds.append({"type": "tuic", "tag": name(prefix, "TUIC"), "server": ip,
                                  "server_port": port, "uuid": c["TUIC_UUID"],
                                  "password": c["TUIC_PASSWORD"], "congestion_control": "bbr",
                                  "tls": {**tls, "alpn": ["h3"]}})
            else:  # HY2
                ob = {"type": "hysteria2", "tag": name(prefix, "HY2-Hop" if hop_range else "HY2"),
                      "server": ip, "server_port": port, "password": c["HY2_PASSWORD"],
                      "up_mbps": 1000, "down_mbps": 1000, "tls": dict(tls)}
                if hop_range:
                    ob["server_ports"] = [f"{hop_range[0]}:{hop_range[1]}"]
                    ob["hop_interval"] = "30s"
                outbounds.append(ob)
    outbounds.append({"type": "direct", "tag": "direct"})
    cfg = {
        "log": {"level": "info", "timestamp": True},
        "inbounds": [
            {"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 2080}
        ],
        "outbounds": outbounds,
        "route": {"final": "proxy"},
    }
    return json.dumps(cfg, ensure_ascii=False, indent=2) + "\n"


def build_v2ray(c: dict) -> str:
    host = c["NODE_HOST"]
    q = urllib.parse.urlencode
    hop_range = hop(c)
    links = []
    for prefix, ip in nodes(c):
        for proto, port in protocols(c):
            if proto == "AnyTLS":
                links.append("anytls://{pw}@{ip}:{port}?{qs}#{frag}".format(
                    pw=urllib.parse.quote(c["ANYTLS_PASSWORD"], safe=""), ip=ip, port=port,
                    qs=q({"sni": host, "insecure": "1" if insecure(c) else "0"}, safe=":"),
                    frag=urllib.parse.quote(name(prefix, "AnyTLS"))))
            elif proto == "TUIC":
                links.append("tuic://{uuid}:{pw}@{ip}:{port}?{qs}#{frag}".format(
                    uuid=c["TUIC_UUID"], pw=urllib.parse.quote(c["TUIC_PASSWORD"], safe=""),
                    ip=ip, port=port,
                    qs=q({"sni": host, "alpn": "h3", "congestion_control": "bbr",
                          "udp_relay_mode": "native",
                          "allow_insecure": "1" if insecure(c) else "0"}, safe=":"),
                    frag=urllib.parse.quote(name(prefix, "TUIC"))))
            else:  # HY2
                params = {"sni": host, "insecure": "1" if insecure(c) else "0"}
                if hop_range:
                    params["mport"] = f"{hop_range[0]}-{hop_range[1]}"
                links.append("hysteria2://{pw}@{ip}:{port}?{qs}#{frag}".format(
                    pw=urllib.parse.quote(c["HY2_PASSWORD"], safe=""), ip=ip, port=port,
                    qs=q(params, safe=":"),
                    frag=urllib.parse.quote(name(prefix, "HY2-Hop" if hop_range else "HY2"))))
    body = "\n".join(links) + "\n"
    return base64.b64encode(body.encode()).decode() + "\n"


def write_private(path: Path, text: str) -> None:
    path.write_text(text, encoding="utf-8")
    os.chmod(path, 0o640)
    try:
        os.chown(path, 0, web_group())
    except (KeyError, PermissionError, OSError):
        pass


def main() -> None:
    c = load_creds()
    outdir = OUT_ROOT / c["SUB_TOKEN"]
    outdir.mkdir(parents=True, exist_ok=True)
    os.chmod(OUT_ROOT, 0o755)
    os.chmod(outdir, 0o750)
    try:
        os.chown(outdir, 0, web_group())
    except (KeyError, PermissionError, OSError):
        pass

    files = {
        "clash.yaml": build_clash(c),
        "mihomo.yaml": build_clash(c),
        "singbox.json": build_singbox(c),
        "v2ray.txt": build_v2ray(c),
    }
    for file_name, text in files.items():
        write_private(outdir / file_name, text)
        print(f"wrote {file_name}: {len(text)} bytes")
    print(f"output dir: {outdir}")
    print(f"protocols: {', '.join(p for p, _ in protocols(c))}"
          + (f" (hop {hop(c)[0]}-{hop(c)[1]})" if hop(c) else ""))
    print(f"fleet nodes: {len(nodes(c)) * len(protocols(c))}")


if __name__ == "__main__":
    main()
