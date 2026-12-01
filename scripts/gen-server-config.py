#!/usr/bin/env python3
"""Render /etc/sing-box/config.json from the local credentials vault."""
import grp, json, os, pwd, sys
from pathlib import Path

CREDS = Path("/root/.config/opencode/secrets/proxy-node/creds.env")
TARGET = Path("/etc/sing-box/config.json")
TLS_DIR = Path("/etc/sing-box/tls")


def load_creds():
    out = {}
    for line in CREDS.read_text().splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    for k in ("NODE_HOST", "ANYTLS_PASSWORD", "HY2_PASSWORD", "TUIC_UUID", "TUIC_PASSWORD"):
        if not out.get(k):
            sys.exit(f"missing: {k}")
    return out


def main():
    c = load_creds()
    anytls_port = int(c.get("ANYTLS_PORT", 8443))
    tuic_port = int(c.get("TUIC_PORT", 8444))
    hy2_port = int(c.get("HY2_PORT", 8445))
    tls = {"enabled": True, "certificate_path": str(TLS_DIR / "fullchain.pem"),
           "key_path": str(TLS_DIR / "privkey.pem"), "server_name": c["NODE_HOST"]}
    cfg = {"log": {"level": "warn", "timestamp": True}, "inbounds": [
        {"type": "anytls", "tag": "anytls-in", "listen": "0.0.0.0", "listen_port": anytls_port,
         "users": [{"name": "u1", "password": c["ANYTLS_PASSWORD"]}], "tls": tls},
        {"type": "hysteria2", "tag": "hy2-in", "listen": "0.0.0.0", "listen_port": hy2_port,
         "up_mbps": 300, "down_mbps": 500, "users": [{"name": "u1", "password": c["HY2_PASSWORD"]}],
         "tls": tls, "masquerade": "https://cn.bing.com/"},
        {"type": "tuic", "tag": "tuic-in", "listen": "0.0.0.0", "listen_port": tuic_port,
         "users": [{"name": "u1", "uuid": c["TUIC_UUID"], "password": c["TUIC_PASSWORD"]}],
         "congestion_control": "bbr", "zero_rtt_handshake": False,
         "tls": {**tls, "alpn": ["h3"]}},
    ], "outbounds": [{"type": "direct", "tag": "direct"}]}
    TARGET.write_text(json.dumps(cfg, ensure_ascii=False, indent=2) + "\n")
    os.chmod(TARGET, 0o640)
    try:
        uid = pwd.getpwnam("sing-box").pw_uid; gid = grp.getgrnam("sing-box").pw_gid
        os.chown(TARGET, uid, gid)
    except (KeyError, PermissionError):
        pass
    print(f"rendered {TARGET} (anytls={anytls_port} tuic={tuic_port} hy2={hy2_port})")


if __name__ == "__main__":
    main()
EOF
python3 -m py_compile /root/singbox-triple-proxy/scripts/gen-server-config.py && echo 'syntax OK'