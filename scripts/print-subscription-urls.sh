#!/bin/sh
TOKEN=$(grep '^SUB_TOKEN=' /root/.config/opencode/secrets/proxy-node/creds.env 2>/dev/null | cut -d= -f2)
if [ -z "$TOKEN" ]; then echo "SUB_TOKEN not found"; exit 1; fi
HOST=$(grep '^NODE_HOST=' /root/.config/opencode/secrets/proxy-node/creds.env 2>/dev/null | cut -d= -f2)
echo "https://${HOST}/${TOKEN}/clash.yaml"
echo "https://${HOST}/${TOKEN}/mihomo.yaml"
echo "https://${HOST}/${TOKEN}/singbox.json"
echo "https://${HOST}/${TOKEN}/v2ray.txt"
