#!/usr/bin/env python3
"""Generate Clash / mihomo / sing-box / v2ray subscriptions for the 3-node proxy fleet.

Reads credentials from the local secrets vault, writes static files under
/var/www/proxy-sub/<SUB_TOKEN>/ for nginx to serve.

Fleet: local machine + Tokyo upgrade + San Jose free. All three run the same
sing-box four-protocol config (AnyTLS 8443 / TUIC 8444 / HY2 8445 + UDP hop / Snell 8446),
share the same credentials and the node.990275.xyz TLS certificate. Clients
connect to each node by IP with SNI=node.990275.xyz so the cert validates.

Never prints credential values; only file names, sizes and permissions.
"""
import base64
import json
import os
import sys
import urllib.parse
from pathlib import Path

CREDS = Path("/root/.config/opencode/secrets/proxy-node/creds.env")
OUT_ROOT = Path("/var/www/proxy-sub")
WEB_GROUP = "www-data"

# (label, ip credential key) — label prefix for node names, IP from creds
NODES = [
    ("本机", "NODE_IP"),
    ("东京", "TOKYO_IP"),
    ("圣何塞", "SJFREE_IP"),
]
PROTOCOLS = ("AnyTLS", "HY2-Hop", "TUIC", "Snell")


def load_creds() -> dict:
    if not CREDS.is_file():
        sys.exit(f"missing credentials file: {CREDS}")
    out = {}
    for line in CREDS.read_text(encoding="utf-8").splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    required = ("NODE_HOST", "NODE_IP", "TOKYO_IP", "SJFREE_IP", "ANYTLS_PASSWORD",
                "HY2_PASSWORD", "TUIC_UUID", "TUIC_PASSWORD", "SNELL_PSK", "SUB_TOKEN")
    missing = [k for k in required if not out.get(k)]
    if missing:
        sys.exit(f"missing credential keys: {', '.join(missing)}")
    return out


def fleet(c: dict) -> list:
    """Return [(label, name_prefix, ip), ...] for all three machines."""
    return [(label, label, c[ipkey]) for label, ipkey in NODES]


def name(prefix: str, proto: str) -> str:
    return f"{prefix}-{proto}"


def yq(value: str) -> str:
    """JSON-encode a scalar; valid YAML and safe for special characters."""
    return json.dumps(value, ensure_ascii=False)


def build_clash(c: dict) -> str:
    host = c["NODE_HOST"]
    proxies = []
    for prefix, label, ip in fleet(c):
        proxies += [
            f"  - name: {yq(name(prefix, 'AnyTLS'))}",
            "    type: anytls",
            f"    server: {yq(ip)}",
            "    port: 8443",
            f"    password: {yq(c['ANYTLS_PASSWORD'])}",
            f"    sni: {yq(host)}",
            "    udp: true",
            "    skip-cert-verify: false",
            f"  - name: {yq(name(prefix, 'HY2-Hop'))}",
            "    type: hysteria2",
            f"    server: {yq(ip)}",
            "    port: 8445",
            "    ports: 20000-30000",
            f"    password: {yq(c['HY2_PASSWORD'])}",
            f"    sni: {yq(host)}",
            '    up: "1000 Mbps"',
            '    down: "1000 Mbps"',
            "    skip-cert-verify: false",
            f"  - name: {yq(name(prefix, 'TUIC'))}",
            "    type: tuic",
            f"    server: {yq(ip)}",
            "    port: 8444",
            f"    uuid: {yq(c['TUIC_UUID'])}",
            f"    password: {yq(c['TUIC_PASSWORD'])}",
            f"    sni: {yq(host)}",
            "    alpn:",
            "      - h3",
            "    congestion-controller: bbr",
            "    udp-relay-mode: native",
            "    skip-cert-verify: false",
            f"  - name: {yq(name(prefix, 'Snell'))}",
            "    type: snell",
            f"    server: {yq(ip)}",
            "    port: 8446",
            f"    psk: {yq(c['SNELL_PSK'])}",
            "    version: 6",
            "    mode: default",
            "    udp: false",
            "    reuse: false",
        ]
    all_names = [name(p, proto) for p, _, _ in fleet(c) for proto in PROTOCOLS]
    lines = [
        "# Clash / mihomo / Clash Verge / ClashX Meta — 3 machines x 4 protocols",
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
    tls = {"enabled": True, "server_name": host}
    outbounds = [
        {"type": "selector", "tag": "proxy", "outbounds": ["auto"] + [name(p, proto) for p, _, _ in fleet(c) for proto in PROTOCOLS], "default": "auto"},
        {"type": "urltest", "tag": "auto", "outbounds": [name(p, proto) for p, _, _ in fleet(c) for proto in PROTOCOLS],
         "url": "https://www.gstatic.com/generate_204", "interval": "5m", "tolerance": 50},
    ]
    for prefix, label, ip in fleet(c):
        outbounds += [
            {"type": "anytls", "tag": name(prefix, "AnyTLS"), "server": ip, "server_port": 8443,
             "password": c["ANYTLS_PASSWORD"], "tls": dict(tls)},
            {"type": "hysteria2", "tag": name(prefix, "HY2-Hop"), "server": ip, "server_port": 8445,
             "password": c["HY2_PASSWORD"], "up_mbps": 1000, "down_mbps": 1000, "tls": dict(tls)},
            {"type": "tuic", "tag": name(prefix, "TUIC"), "server": ip, "server_port": 8444,
             "uuid": c["TUIC_UUID"], "password": c["TUIC_PASSWORD"],
             "congestion_control": "bbr", "tls": {**tls, "alpn": ["h3"]}},
            {"type": "snell", "tag": name(prefix, "Snell"), "server": ip, "server_port": 8446,
             "version": 6, "psk": c["SNELL_PSK"], "mode": "default",
             "network": "tcp", "reuse": False},
        ]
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
    links = []
    for prefix, label, ip in fleet(c):
        links += [
            "anytls://{pw}@{ip}:8443?{qs}#{frag}".format(
                pw=urllib.parse.quote(c["ANYTLS_PASSWORD"], safe=""), ip=ip,
                qs=q({"sni": host, "insecure": "0"}, safe=":"),
                frag=urllib.parse.quote(name(prefix, "AnyTLS"))),
            "hysteria2://{pw}@{ip}:8445?{qs}#{frag}".format(
                pw=urllib.parse.quote(c["HY2_PASSWORD"], safe=""), ip=ip,
                qs=q({"sni": host, "insecure": "0", "mport": "20000-30000"}, safe=":"),
                frag=urllib.parse.quote(name(prefix, "HY2-Hop"))),
            "tuic://{uuid}:{pw}@{ip}:8444?{qs}#{frag}".format(
                uuid=c["TUIC_UUID"], pw=urllib.parse.quote(c["TUIC_PASSWORD"], safe=""), ip=ip,
                qs=q({"sni": host, "alpn": "h3", "congestion_control": "bbr",
                      "udp_relay_mode": "native", "allow_insecure": "0"}, safe=":"),
                frag=urllib.parse.quote(name(prefix, "TUIC"))),
            "snell://{psk}@{ip}:8446?{qs}#{frag}".format(
                psk=urllib.parse.quote(c["SNELL_PSK"], safe=""), ip=ip,
                qs=q({"version": "6", "mode": "default", "udp": "false", "reuse": "false"}, safe=":"),
                frag=urllib.parse.quote(name(prefix, "Snell"))),
        ]
    body = "\n".join(links) + "\n"
    return base64.b64encode(body.encode()).decode() + "\n"


def write_private(path: Path, text: str) -> None:
    path.write_text(text, encoding="utf-8")
    os.chmod(path, 0o640)
    try:
        import grp
        gid = grp.getgrnam(WEB_GROUP).gr_gid
        os.chown(path, 0, gid)
    except (KeyError, PermissionError):
        pass


def main() -> None:
    c = load_creds()
    outdir = OUT_ROOT / c["SUB_TOKEN"]
    outdir.mkdir(parents=True, exist_ok=True)
    os.chmod(OUT_ROOT, 0o755)
    os.chmod(outdir, 0o750)
    try:
        import grp
        os.chown(outdir, 0, grp.getgrnam(WEB_GROUP).gr_gid)
    except (KeyError, PermissionError):
        pass

    files = {
        "clash.yaml": build_clash(c),
        "mihomo.yaml": build_clash(c),
        "singbox.json": build_singbox(c),
        "v2ray.txt": build_v2ray(c),
    }
    for name_, text in files.items():
        write_private(outdir / name_, text)
        print(f"wrote {name_}: {len(text)} bytes")
    print(f"output dir: {outdir} (mode 750 root:{WEB_GROUP})")
    print(f"fleet nodes: {len(fleet(c)) * len(PROTOCOLS)}")


if __name__ == "__main__":
    main()
